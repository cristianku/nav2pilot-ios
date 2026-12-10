import Foundation
import Observation

public enum ConnectionState: Equatable {
    case unknown
    case checking
    case online(DeviceStatus)
    case unreachable(String)
}

/// What the route map needs: the user's Mapbox token, the Directions API and the phone's position.
public struct RoutePlanning {
    public let mapboxTokenStore: TokenStore
    public let verifier: MapboxTokenVerifier
    public let directions: MapboxDirections
    public let location: LocationProvider

    public init(mapboxTokenStore: TokenStore, verifier: MapboxTokenVerifier, directions: MapboxDirections, location: LocationProvider) {
        self.mapboxTokenStore = mapboxTokenStore
        self.verifier = verifier
        self.directions = directions
        self.location = location
    }
}

public struct SendFeedback: Equatable {
    public let success: Bool
    public let message: String
    public let time: Date
}

/// State and actions shared by the app screens and the share extension.
///
/// Every action is `async` and returns when its work is done, so the UI wraps calls in a Task and the
/// tests simply await them. A newer resolve or connection check makes the result of an older one obsolete.
@MainActor
@Observable
public final class MainViewModel {
    // destination
    public private(set) var destination: Destination?
    public private(set) var destinationSource = ""
    public private(set) var resolving = false
    public private(set) var resolveError = ""
    public private(set) var choices: [Destination] = []
    /// Places matching what is being typed, before Return is pressed.
    public private(set) var suggestions: [Destination] = []
    public private(set) var voiceRequest = 0
    public private(set) var voiceQuery = ""
    public func voiceSearch(_ text: String) async {
        let query = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        voiceQuery = query
        voiceRequest += 1
        requestSendTab()
        await resolve {
            let result = await self.resolver.resolveTyped(query)
            if case .resolved(let place, _) = result { return .choices(query: query, candidates: [place]) }
            return result
        }
    }
    /// Opening hours (and more) of the search results and the destination from OpenStreetMap, by
    /// PlaceInfoLookup.key; empty for a place OpenStreetMap has nothing for. See `info(for:)`.
    public private(set) var placeInfo: [String: PlaceInfo] = [:]

    // device commands
    public private(set) var connection = ConnectionState.unknown
    public private(set) var sending = false
    public private(set) var feedback: SendFeedback?

    // account and devices
    public private(set) var hasToken = false
    public private(set) var tokenExpirySeconds: Int64?
    public private(set) var accountEmail = ""
    public private(set) var accountBusy = false
    public private(set) var accountMessage = ""
    public var tokenSheetVisible = false
    public private(set) var refreshingDevices = false
    public private(set) var devicesMessage = ""
    public private(set) var geocoderAvailable = true

    // Mapbox account and route preview
    public private(set) var hasMapboxToken = false
    public private(set) var mapboxBusy = false
    public private(set) var mapboxMessage = ""
    public var mapboxSheetVisible = false
    public private(set) var routes: [RoutePreview] = []
    public private(set) var selectedRouteIndex = 0
    public private(set) var stops: [Destination] = []
    public private(set) var routesLoading = false
    public private(set) var routesMessage = ""
    public private(set) var origin: LatLng?

    // points of interest from OpenStreetMap on the map
    /// The category shown (or being looked up), nil when the places are hidden.
    public private(set) var placesCategory: PlaceCategory?
    public private(set) var places: [Place] = []
    public private(set) var placesLoading = false
    public private(set) var placesArea: MapArea?
    /// Why no places are shown: none found, or OpenStreetMap could not answer.
    public private(set) var placesMessage = ""
    /// Incremented with each new placesMessage, so that the screen shows it once.
    public private(set) var placesMessageRequest = 0

    // stored data
    public private(set) var devices: [PairedDevice] = []
    public private(set) var selectedDongleId = ""
    public private(set) var favorites: [Favorite] = []
    public private(set) var shortcuts: [Favorite] = []
    public private(set) var recentSent: [Favorite] = []
    public func setShortcut(_ slot: String, to place: Destination?) {
        favoritesRepository.setShortcut(slot, to: place)
        shortcuts = favoritesRepository.entries("shortcuts")
    }
    public func clearRecent() {
        favoritesRepository.clearRecent()
        recentSent = []
    }

    /// Incremented when the Send tab should be brought to front (share received, favorite picked).
    public private(set) var showSendTabRequest = 0
    /// Incremented when the map should move to the phone's position (the recentre button).
    public private(set) var recenterRequest = 0

    private let resolver: DestinationResolver
    private let placeSearch: PlaceSearch
    private let transports: TransportRegistry
    private let commaTransport: CommaAthenaTransport
    private let tokenStore: TokenStore
    private let favoritesRepository: FavoritesRepository
    private let deviceRepository: DeviceRepository
    private let now: () -> Date
    private let routePlanning: RoutePlanning?
    /// The Mapbox token that goes to the car with every destination, also from the share extension (no route map).
    private let mapboxTokenStore: TokenStore?
    /// The same sender as CarPlay's: the Mapbox token first, then the destination or the route.
    private let sender: DestinationSender
    private let placesSource: OverpassPlaces?
    private let placeInfoLookup: PlaceInfoLookup?
    public let parking: BaselParking?

    private var resolveGeneration = 0
    private var connectionGeneration = 0
    private var routesGeneration = 0
    private var placesGeneration = 0
    private var suggestionTask: Task<Void, Never>?
    /// The last lookup of opening hours (tests await it).
    private(set) var placeInfoTask: Task<Void, Never>?
    /// How long the typing has to stop before the suggestions are looked up.
    private let typingPause: Duration

    public init(
        resolver: DestinationResolver,
        placeSearch: PlaceSearch,
        transports: TransportRegistry,
        tokenStore: TokenStore,
        favoritesRepository: FavoritesRepository,
        deviceRepository: DeviceRepository,
        routePlanning: RoutePlanning? = nil,
        mapboxTokenStore: TokenStore? = nil,
        places: OverpassPlaces? = nil,
        placeInfoLookup: PlaceInfoLookup? = nil,
        parking: BaselParking? = nil,
        typingPause: Duration = .milliseconds(300),
        now: @escaping () -> Date = { Date() }
    ) {
        self.resolver = resolver
        self.placeSearch = placeSearch
        self.transports = transports
        self.commaTransport = transports.comma
        self.tokenStore = tokenStore
        self.favoritesRepository = favoritesRepository
        self.deviceRepository = deviceRepository
        self.now = now
        self.typingPause = typingPause
        self.routePlanning = routePlanning
        self.placesSource = places
        self.placeInfoLookup = placeInfoLookup
        self.parking = parking
        let tokens: TokenStore?
        if let store = mapboxTokenStore {
            tokens = store
        } else {
            tokens = routePlanning?.mapboxTokenStore
        }
        self.mapboxTokenStore = tokens
        self.sender = DestinationSender(transports: transports, mapboxToken: {
            return tokens?.load()
        })
        geocoderAvailable = placeSearch.isAvailable()
        copyStoredData()
    }

    /// Reads the token state and checks the selected device. Called when a screen appears.
    public func start() async {
        refreshTokenState()
        await checkConnection()
    }

    /// Re-reads devices, favorites and the token: the share extension may have changed them.
    public func reloadStoredData() {
        deviceRepository.reload()
        favoritesRepository.reload()
        copyStoredData()
        refreshTokenState()
    }

    // MARK: - destination input

    public func handleShare(text: String, subject: String) async {
        requestSendTab()
        await resolve {
            await self.resolver.resolveShared(text: text, subject: subject)
        }
    }

    public func handleLink(_ link: String) async {
        requestSendTab()
        await resolve {
            await self.resolver.resolveLink(link, title: "", details: "", source: DestinationResolver.sourceLink)
        }
    }

    public func search(_ text: String) async {
        await resolve {
            await self.resolver.resolveTyped(text)
        }
    }

    /// Suggestions for the text in the search field, looked up once the typing pauses. Names only: coordinates and
    /// map links wait for Return. The returned task ends when the suggestions are in (tests await it).
    @discardableResult
    public func typeSearch(_ text: String) -> Task<Void, Never>? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !geocoderAvailable || !MainViewModel.suggestsFor(query) {
            clearSuggestions()
            return nil
        }
        // the earlier suggestions stay until these replace them, so the list does not blink with every letter
        suggestionTask?.cancel()
        let task = Task {
            do {
                try await Task.sleep(for: typingPause)
            } catch {
                // more typing came first
                return
            }
            let found: [Destination]
            do {
                found = try await placeSearch.search(query, maxResults: MainViewModel.maxSuggestions)
            } catch {
                // suggestions are a help: without them Return still searches and reports the error
                found = []
            }
            if !Task.isCancelled {
                suggestions = found
            }
        }
        suggestionTask = task
        return task
    }

    private static func suggestsFor(_ query: String) -> Bool {
        if query.count < minSuggestionCharacters {
            return false
        }
        if CoordinateParser.parse(query) != nil {
            return false
        }
        return ShareTextParser.parse(query, subject: "").link.isEmpty
    }

    private func clearSuggestions() {
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestions = []
    }

    public func chooseCandidate(_ candidate: Destination) {
        destination = candidate
        destinationSource = DestinationResolver.sourceSearch
        choices = []
        clearSuggestions()
        resolveError = ""
        feedback = nil
        destinationChanged()
    }

    public func selectFavorite(_ favorite: Favorite) {
        resolveGeneration += 1
        destination = favorite.destination
        destinationSource = DestinationResolver.sourceFavorite
        choices = []
        clearSuggestions()
        resolving = false
        resolveError = ""
        feedback = nil
        requestSendTab()
        destinationChanged()
    }

    /// Send button on a favorite: select it (brings the Send tab up, where the feedback shows) and send it.
    public func sendFavorite(_ favorite: Favorite) async {
        if sending {
            return
        }
        selectFavorite(favorite)
        await sendDestination()
    }

    /// Long press on the map with no destination yet: that point becomes the destination.
    public func pickOnMap(latitude: Double, longitude: Double) {
        if !CoordinateRules.isValid(latitude: latitude, longitude: longitude) {
            return
        }
        resolveGeneration += 1
        destination = Destination(latitude: latitude, longitude: longitude, name: "Dropped pin")
        destinationSource = DestinationResolver.sourceMap
        choices = []
        clearSuggestions()
        resolving = false
        resolveError = ""
        feedback = nil
        destinationChanged()
    }

    /// Closes the search results without choosing one.
    public func dismissChoices() {
        choices = []
        clearSuggestions()
        resolveError = ""
    }

    /// The phone's position for the map ("you are here"); [recenter] also moves the map there.
    /// The first call asks for the location permission.
    @discardableResult
    public func refreshMyLocation(recenter: Bool) async -> Bool {
        guard let planning = routePlanning else {
            return false
        }
        guard let position = await planning.location.currentLocation() else {
            return false
        }
        origin = position
        if recenter {
            recenterRequest += 1
        }
        return true
    }

    public func clearSelection() {
        resolveGeneration += 1
        destination = nil
        destinationSource = ""
        choices = []
        clearSuggestions()
        resolving = false
        resolveError = ""
        feedback = nil
        destinationChanged()
    }

    public func isFavorite(_ candidate: Destination?) -> Bool {
        guard let candidate = candidate else {
            return false
        }
        // reads the observed `favorites`, so views showing the heart update when it changes
        for favorite in favorites {
            if favorite.destination.sameFavorite(as: candidate) {
                return true
            }
        }
        return false
    }

    public func toggleFavorite() {
        if let destination { toggleFavorite(destination) }
    }

    public func toggleFavorite(_ current: Destination) {
        if let existing = favoritesRepository.findByLocation(current) {
            favoritesRepository.remove(existing.id)
        } else {
            favoritesRepository.add(current)
        }
        favorites = favoritesRepository.favorites
    }

    public func removeFavorite(_ id: String) {
        favoritesRepository.remove(id)
        favorites = favoritesRepository.favorites
    }

    private func resolve(_ work: () async -> ResolveOutcome) async {
        resolveGeneration += 1
        let generation = resolveGeneration
        resolving = true
        resolveError = ""
        choices = []
        clearSuggestions()

        let outcome = await work()
        if generation != resolveGeneration {
            // cancelled or replaced by a newer request
            return
        }
        placeInfoTask = nil
        apply(outcome)
        // the results are listed already; their opening hours follow
        await placeInfoTask?.value
    }

    private func apply(_ outcome: ResolveOutcome) {
        resolving = false
        switch outcome {
        case .resolved(let resolved, let source):
            destination = resolved
            destinationSource = source
            choices = []
            clearSuggestions()
            resolveError = ""
            feedback = nil
            destinationChanged()
        case .choices(_, let candidates):
            choices = candidates
            resolveError = ""
            lookUpInfo(candidates)
        case .failed(let reason):
            choices = []
            clearSuggestions()
            resolveError = reason
        }
    }

    private func requestSendTab() {
        showSendTabRequest += 1
    }

    // MARK: - device commands

    public func selectedDevice() -> PairedDevice? {
        return deviceRepository.selectedDevice()
    }

    public func selectDevice(_ dongleId: String) async {
        deviceRepository.select(dongleId)
        copyStoredData()
        connection = .unknown
        feedback = nil
        await checkConnection()
    }

    public func checkConnection() async {
        connectionGeneration += 1
        let generation = connectionGeneration
        guard let device = deviceRepository.selectedDevice() else {
            connection = .unknown
            return
        }
        if device.backend == .commaAthena && !hasToken {
            connection = .unknown
            return
        }
        connection = .checking
        let result = await transports.forDevice(device).checkStatus(device)
        if generation != connectionGeneration {
            return
        }
        switch result {
        case .success(let status):
            connection = .online(status)
        case .failure(let error):
            connection = .unreachable(TransportErrorText.describe(error))
        }
    }

    public func sendDestination() async {
        guard let current = destination else {
            return
        }
        guard let device = deviceRepository.selectedDevice() else {
            return
        }
        if sending {
            return
        }
        sending = true
        feedback = nil
        let outcome = await sender.send(current, to: device, waypoints: plannedWaypoints())
        if outcome.success {
            favoritesRepository.recordSent(current)
            recentSent = favoritesRepository.entries("recentSent")
        }
        feedback = SendFeedback(success: outcome.success, message: outcome.message, time: now())
        sending = false
    }

    public func clearDestinationOnDevice() async {
        guard let device = deviceRepository.selectedDevice() else {
            return
        }
        if sending {
            return
        }
        sending = true
        feedback = nil
        let result = await transports.forDevice(device).clearDestination(device)
        switch result {
        case .success:
            feedback = SendFeedback(success: true, message: "Destination cleared on \(device.displayName()).", time: now())
        case .failure(let error):
            feedback = SendFeedback(success: false, message: TransportErrorText.describe(error), time: now())
        }
        sending = false
    }

    // MARK: - account and devices

    public func showTokenSheet() {
        accountMessage = ""
        tokenSheetVisible = true
    }

    public func hideTokenSheet() {
        accountMessage = ""
        tokenSheetVisible = false
    }

    /// Verifies `rawToken` against the comma API and stores it in the Keychain only when it is accepted.
    public func saveToken(_ rawToken: String) async {
        let token = TokenStore.normalize(rawToken)
        if token.isEmpty {
            accountMessage = "Paste a token first."
            return
        }
        if !JwtInfo.looksLikeJwt(token) {
            accountMessage = "This does not look like a JWT (three parts separated by dots)."
            return
        }
        accountBusy = true
        accountMessage = ""
        let result = await commaTransport.verifyToken(token)
        switch result {
        case .success(let account):
            do {
                try tokenStore.save(token)
            } catch {
                accountBusy = false
                accountMessage = "Token not saved. " + error.localizedDescription
                return
            }
            accountBusy = false
            tokenSheetVisible = false
            accountEmail = account.email
            accountMessage = ""
            refreshTokenState()
            await refreshDevices()
        case .failure(let error):
            accountBusy = false
            accountMessage = "Token not saved. " + TransportErrorText.describe(error)
        }
    }

    public func removeToken() {
        tokenStore.clear()
        hasToken = false
        tokenExpirySeconds = nil
        accountEmail = ""
        connection = .unknown
    }

    public func refreshDevices() async {
        if refreshingDevices {
            return
        }
        refreshingDevices = true
        devicesMessage = ""
        let result = await commaTransport.listDevices()
        switch result {
        case .success(let accountDevices):
            deviceRepository.replaceAccountDevices(accountDevices)
            copyStoredData()
            var message = "\(accountDevices.count) device(s) on the comma account."
            if accountDevices.isEmpty {
                message = "No devices on this comma account."
            }
            refreshingDevices = false
            devicesMessage = message
            await checkConnection()
        case .failure(let error):
            refreshingDevices = false
            devicesMessage = TransportErrorText.describe(error)
        }
    }

    /// Returns an error message, or "" when the device was added.
    public func addManualDevice(dongleIdText: String, alias: String) async -> String {
        let dongleId = DongleIdRules.normalize(dongleIdText)
        if !DongleIdRules.isValid(dongleId) {
            return "A dongle ID is 16 hexadecimal characters (0-9, a-f)."
        }
        let device = PairedDevice(
            dongleId: dongleId,
            alias: alias.trimmingCharacters(in: .whitespacesAndNewlines),
            backend: .commaAthena,
            addedManually: true
        )
        if !deviceRepository.addManual(device) {
            return "This device is already in the list."
        }
        copyStoredData()
        if deviceRepository.devices.count == 1 {
            await checkConnection()
        }
        return ""
    }

    public func removeDevice(_ dongleId: String) async {
        let wasSelected = deviceRepository.selectedDongleId == dongleId
        deviceRepository.remove(dongleId)
        copyStoredData()
        if wasSelected {
            connection = .unknown
            await checkConnection()
        }
    }

    // MARK: - Mapbox account and route preview

    public var routePlanningAvailable: Bool {
        return routePlanning != nil
    }

    /// The user's Mapbox public token, for the map view.
    public func mapboxAccessToken() -> String? {
        return routePlanning?.mapboxTokenStore.load()
    }

    public func showMapboxSheet() {
        mapboxMessage = ""
        mapboxSheetVisible = true
    }

    public func hideMapboxSheet() {
        mapboxMessage = ""
        mapboxSheetVisible = false
    }

    /// Checks `rawToken` with Mapbox's Tokens API and stores it in the Keychain only when it is a valid public token.
    public func saveMapboxToken(_ rawToken: String) async {
        guard let planning = routePlanning else {
            return
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty {
            mapboxMessage = "Paste a token first."
            return
        }
        if MapboxTokenRules.isSecretToken(token) {
            mapboxMessage = "This is a secret token (sk.). Paste your Default public token (pk.) instead."
            return
        }
        if !MapboxTokenRules.isPublicToken(token) {
            mapboxMessage = "A Mapbox public token starts with pk. (Default public token on the Tokens page)."
            return
        }
        mapboxBusy = true
        mapboxMessage = ""
        let check = await planning.verifier.verify(token)
        switch check {
        case .valid:
            do {
                try planning.mapboxTokenStore.save(token)
            } catch {
                mapboxBusy = false
                mapboxMessage = "Token not saved. " + error.localizedDescription
                return
            }
            mapboxBusy = false
            mapboxSheetVisible = false
            hasMapboxToken = true
            // the selected car gets it right away; if it is off, with the next destination
            if let device = deviceRepository.selectedDevice() {
                await sendMapboxToken(token, to: device)
            }
            await refreshRoutes()
        case .rejected(let code):
            mapboxBusy = false
            mapboxMessage = "Token not saved: Mapbox answered \(code)."
        case .failed(let error):
            mapboxBusy = false
            mapboxMessage = "Token not saved. " + TransportErrorText.describe(error)
        }
    }

    /// Removes the token from this phone and from the selected car, which goes back to comma's route service.
    public func removeMapboxToken() async {
        routePlanning?.mapboxTokenStore.clear()
        hasMapboxToken = false
        routesGeneration += 1
        routes = []
        routesLoading = false
        routesMessage = ""
        if let device = deviceRepository.selectedDevice() {
            await sendMapboxToken("", to: device)
        }
    }

    /// The car asks Mapbox for its routes with this token ("" removes it). Silent on purpose: a car that is off,
    /// or runs software without setMapboxToken (unmodified openpilot), keeps routing as before, and the token
    /// goes again with the next destination.
    private func sendMapboxToken(_ token: String, to device: PairedDevice) async {
        _ = await transports.forDevice(device).setMapboxToken(device, token)
    }

    /// Route previews from the phone's position to the destination through the stops.
    public func refreshRoutes() async {
        routesGeneration += 1
        let generation = routesGeneration
        guard let planning = routePlanning, let target = destination, hasMapboxToken else {
            routes = []
            routesLoading = false
            routesMessage = ""
            return
        }
        routesLoading = true
        routesMessage = ""

        let position = await planning.location.currentLocation()
        if generation != routesGeneration {
            return
        }
        origin = position
        guard let start = position else {
            routes = []
            routesLoading = false
            routesMessage = "The route preview starts from this phone's position: allow location access in Settings."
            return
        }

        var stopPoints: [LatLng] = []
        for stop in stops {
            stopPoints.append(LatLng(latitude: stop.latitude, longitude: stop.longitude))
        }
        let result = await planning.directions.routes(
            from: start,
            stops: stopPoints,
            to: LatLng(latitude: target.latitude, longitude: target.longitude)
        )
        if generation != routesGeneration {
            return
        }
        routesLoading = false
        switch result {
        case .success(let found):
            routes = found
            if selectedRouteIndex >= found.count {
                selectedRouteIndex = 0
            }
            if found.isEmpty {
                routesMessage = "Mapbox found no route."
            }
        case .failure(let error):
            routes = []
            selectedRouteIndex = 0
            if error == .unauthorized {
                routesMessage = "Mapbox rejected the token (HTTP 401). Check it in Devices."
            } else {
                routesMessage = TransportErrorText.describe(error)
            }
        }
    }

    public func selectRoute(_ index: Int) {
        if index < 0 || index >= routes.count {
            return
        }
        selectedRouteIndex = index
        feedback = nil
    }

    /// Adds a stop before the destination, in the order they are added.
    public func addStop(latitude: Double, longitude: Double) async {
        if !CoordinateRules.isValid(latitude: latitude, longitude: longitude) {
            return
        }
        if destination == nil || stops.count >= MainViewModel.maxStops {
            return
        }
        stops.append(Destination(latitude: latitude, longitude: longitude, name: "Stop \(stops.count + 1)"))
        selectedRouteIndex = 0
        feedback = nil
        await refreshRoutes()
    }

    public func removeStop(at index: Int) async {
        if index < 0 || index >= stops.count {
            return
        }
        stops.remove(at: index)
        var renamed: [Destination] = []
        for (position, stop) in stops.enumerated() {
            var updated = stop
            updated.name = "Stop \(position + 1)"
            renamed.append(updated)
        }
        stops = renamed
        selectedRouteIndex = 0
        feedback = nil
        await refreshRoutes()
    }

    /// What the device gets besides the destination: the stops, or via points of the alternative picked on the map.
    func plannedWaypoints() -> [RouteWaypoint] {
        var waypoints: [RouteWaypoint] = []
        for stop in stops {
            waypoints.append(RouteWaypoint(latitude: stop.latitude, longitude: stop.longitude, via: false))
        }
        if waypoints.isEmpty && selectedRouteIndex > 0 && selectedRouteIndex < routes.count {
            waypoints = RouteShaping.viaPoints(along: routes[selectedRouteIndex])
        }
        return waypoints
    }

    // MARK: - points of interest

    /// False in the share extension, which has no map.
    public var placesAvailable: Bool {
        return placesSource != nil
    }

    /// The places of `category` in `area`, the part of the map the user sees (nil until the map has reported it).
    private var parkingOSM: [Place] = []
    public func refreshParking() async {
        guard let parking, placesCategory == .parking, !placesLoading, let area = placesArea else { return }
        let generation = placesGeneration
        let official = await parking.places(in: area.limited(to: Self.placesMaxHalfMeters))
        guard generation == placesGeneration, !Task.isCancelled else { return }
        places = parking.merge(official, with: parkingOSM)
    }

    /// They stay on the map until hidden or replaced by another category.
    public func showPlaces(_ category: PlaceCategory, in area: MapArea?) async {
        guard let source = placesSource else {
            return
        }
        placesGeneration += 1
        let generation = placesGeneration
        guard let area = area else {
            hidePlaces()
            placesNotice("The map is not ready yet. Try again in a moment.")
            return
        }
        placesCategory = category
        placesArea = area
        places = []
        parkingOSM = []
        placesLoading = true
        let limited = area.limited(to: MainViewModel.placesMaxHalfMeters)
        async let osm = source.search(category, in: limited)
        let official = category == .parking ? await parking?.places(in: limited) ?? [] : []
        if generation == placesGeneration && !official.isEmpty { places = official }
        let result = await osm
        if generation != placesGeneration {
            // hidden or replaced by another category meanwhile
            return
        }
        placesLoading = false
        switch result {
        case .success(let fromMap):
            if category == .parking { parkingOSM = fromMap }
            let found = parking?.merge(official, with: fromMap) ?? fromMap
            if found.isEmpty {
                placesCategory = nil
                places = []
                placesNotice(category.label + ": none in this part of the map.")
                return
            }
            places = found
        case .failure(let error):
            if !official.isEmpty { return }
            placesCategory = nil
            places = []
            placesNotice(MainViewModel.placesErrorText(error))
        }
    }

    public func hidePlaces() {
        placesArea = nil
        placesGeneration += 1
        placesCategory = nil
        places = []
        placesLoading = false
    }

    /// A place tapped on the map becomes the destination; the places stay, to compare or add one as a stop.
    public func choosePlace(_ place: Place) {
        resolveGeneration += 1
        // what came with the place: no need to ask again
        if let info = place.info {
            placeInfo[PlaceInfoLookup.key(place.toDestination())] = info
        }
        destination = place.toDestination()
        destinationSource = DestinationResolver.sourcePlaces
        choices = []
        clearSuggestions()
        resolving = false
        resolveError = ""
        feedback = nil
        destinationChanged()
    }

    private func placesNotice(_ message: String) {
        placesMessage = message
        placesMessageRequest += 1
    }

    private static func placesErrorText(_ error: TransportError) -> String {
        switch error {
        case .rateLimited:
            return "OpenStreetMap is busy (HTTP 429). Try again in a moment."
        case .httpFailure(let code, _):
            return "OpenStreetMap did not answer (HTTP \(code)). Try again in a moment."
        case .deviceRejected(let reason):
            return "OpenStreetMap: " + reason
        default:
            return TransportErrorText.describe(error)
        }
    }

    // places are looked up at most this far from the middle of the map: 50 x 50 km
    static let placesMaxHalfMeters = 25_000.0

    // suggestions while typing: from the second character, a few rows under the search field
    static let minSuggestionCharacters = 2
    static let maxSuggestions = 6

    // sunnypilot setNavRoute accepts 20 waypoints; three are left for the via points of an alternative
    public static let maxStops = 10

    /// A new destination starts a new plan. The map view asks for the routes (refreshRoutes) when it sees the change.
    private func destinationChanged() {
        routesGeneration += 1
        stops = []
        selectedRouteIndex = 0
        routes = []
        routesLoading = false
        routesMessage = ""
        if let current = destination {
            lookUpInfo([current])
        }
    }

    // MARK: - opening hours

    /// What the details show about `destination`: its opening hours from OpenStreetMap, its phone and web page
    /// from Apple's map, or else from OpenStreetMap.
    public func info(for destination: Destination) -> PlaceInfo {
        var info = placeInfo[PlaceInfoLookup.key(destination)] ?? PlaceInfo()
        if !destination.phone.isEmpty {
            info.phone = destination.phone
        }
        if !destination.website.isEmpty {
            info.website = destination.website
        }
        return info
    }

    /// What `destination` is, as a kind for PlaceKinds: OpenStreetMap's when it has one with a name, as it says
    /// more than Apple ("shop:furniture" for Apple's "Shop"), else Apple's.
    public func kind(for destination: Destination) -> String {
        if let osmKind = placeInfo[PlaceInfoLookup.key(destination)]?.kind, !PlaceKinds.label(osmKind).isEmpty {
            return osmKind
        }
        return destination.kind
    }

    /// "Furniture store"; "" when unknown, or when it is the name already ("Zürich", a city).
    public func kindLabel(for destination: Destination) -> String {
        let label = PlaceKinds.label(kind(for: destination))
        if label.compare(destination.name, options: .caseInsensitive) == .orderedSame {
            return ""
        }
        return label
    }

    /// Opening hours of `destinations` from OpenStreetMap, for those not known yet: once for a list of results,
    /// once for a new destination, never while typing.
    private func lookUpInfo(_ destinations: [Destination]) {
        guard let lookup = placeInfoLookup else {
            return
        }
        var missing: [Destination] = []
        for destination in destinations {
            if PlaceInfoLookup.wants(destination) && placeInfo[PlaceInfoLookup.key(destination)] == nil {
                missing.append(destination)
            }
        }
        if missing.isEmpty {
            return
        }
        placeInfoTask = Task {
            await lookup.lookup(missing) { found in
                for (key, info) in found {
                    self.placeInfo[key] = info
                }
            }
        }
    }

    private func refreshTokenState() {
        if let planning = routePlanning {
            hasMapboxToken = planning.mapboxTokenStore.hasToken()
        }
        guard let token = tokenStore.load() else {
            hasToken = false
            tokenExpirySeconds = nil
            return
        }
        hasToken = true
        tokenExpirySeconds = JwtInfo.expirySeconds(token)
    }

    private func copyStoredData() {
        shortcuts = favoritesRepository.entries("shortcuts")
        recentSent = favoritesRepository.entries("recentSent")
        devices = deviceRepository.devices
        selectedDongleId = deviceRepository.selectedDongleId
        favorites = favoritesRepository.favorites
    }
}
