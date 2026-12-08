import CoreLocation
import MapKit
import SwiftUI
import UniformTypeIdentifiers

struct MapPickerView: View {
    private enum PostPlacesAction {
        case importBackup
        case exportBackup
    }

    @ObservedObject var viewModel: RelocViewModel
    let switchToConfig: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var searchText = ""
    @State private var searchResults: [PlaceSearchResult] = []
    @State private var isSearching = false
    @State private var searchGeneration = 0
    @State private var searchStatusMessage: String?
    @State private var activeSearch: MKLocalSearch?
    @State private var activeNominatimSearchTask: Task<Void, Never>?
    @StateObject private var searchCompleter = LocationSearchCompleter()
    @FocusState private var isSearchFocused: Bool
    @State private var cameraTarget: CLLocationCoordinate2D?
    @State private var pendingFlyToRealLocation = false
    @State private var visibleMapRegion: MKCoordinateRegion?
    private enum ActiveMapSheet: Identifiable {
        case manualCoordinate
        case places
        case share(SharedFileItem)
        case proxyRules

        var id: String {
            switch self {
            case .manualCoordinate: return "manualCoordinate"
            case .places: return "places"
            case .share(let item): return "share-\(item.id.uuidString)"
            case .proxyRules: return "proxyRules"
            }
        }
    }

    @State private var activeSheet: ActiveMapSheet?
    @State private var pendingPostPlacesAction: PostPlacesAction?
    @State private var showStopConfirm = false
    @State private var copiedAddressToast = false

    private var pendingCameraFocusKey: String? {
        guard let c = viewModel.pendingCameraFocus else { return nil }
        return "\(c.latitude),\(c.longitude)"
    }

    private var floatingCardMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 520 : .infinity
    }

    private var hasSearchDropdown: Bool {
        !searchResults.isEmpty
            || !searchCompleter.suggestions.isEmpty
            || searchStatusMessage != nil
    }

    private var currentSearchRegion: MKCoordinateRegion {
        if let region = visibleMapRegion {
            if viewModel.mapSource.isPureWGS84,
               viewModel.gcj02CorrectionEnabled,
               !CoordinateTransform.isOutsideChina(lat: region.center.latitude, lon: region.center.longitude) {
                let gcjCenter = CoordinateTransform.wgs84ToGCJ02(lat: region.center.latitude, lon: region.center.longitude)
                return MKCoordinateRegion(center: gcjCenter, span: region.span)
            }
            return region
        }
        return MKCoordinateRegion(
            center: viewModel.activeMapCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
        )
    }

    init(viewModel: RelocViewModel, switchToConfig: @escaping () -> Void) {
        self.viewModel = viewModel
        self.switchToConfig = switchToConfig
    }

    var body: some View {
        ZStack(alignment: .top) {
            if viewModel.mapSource.isPureWGS84 {
                WebMercatorMapView(
                    activeCoordinate: viewModel.activeMapCoordinate,
                    activeHeadingDegrees: viewModel.activeHeadingDegrees,
                    isSessionRunning: viewModel.snapshot.isRunning,
                    pendingCoordinate: viewModel.pendingMapCoordinate,
                    mapSource: viewModel.mapSource,
                    cameraTarget: $cameraTarget,
                    onTapCoordinate: { coord in
                        handleMapTap(coord)
                    },
                    onRegionChange: { region in
                        visibleMapRegion = region
                    }
                )
                .ignoresSafeArea()
            } else {
                InteractiveMKMapView(
                    activeCoordinate: viewModel.activeMapCoordinate,
                    activeHeadingDegrees: viewModel.activeHeadingDegrees,
                    isSessionRunning: viewModel.snapshot.isRunning,
                    pendingCoordinate: viewModel.pendingMapCoordinate,
                    mapStyle: viewModel.mapStyle,
                    cameraTarget: $cameraTarget,
                    onTapCoordinate: { coord in
                        handleMapTap(coord)
                    },
                    onRegionChange: { region in
                        visibleMapRegion = region
                    }
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 10) {
                Spacer(minLength: 0)

                HStack(alignment: .bottom) {
                    Spacer()
                    rightControlDock
                }

                fixedLocationCard
                    .frame(maxWidth: floatingCardMaxWidth)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .ignoresSafeArea(.keyboard, edges: .bottom)

            VStack(spacing: 10) {
                searchBar
                if hasSearchDropdown {
                    searchDropdownCard
                } else {
                    topStatusRow

                    if let interrupted = viewModel.interruptedSession, !viewModel.snapshot.isRunning {
                        interruptedRecoveryBanner(interrupted)
                    }
                }
            }
            .frame(maxWidth: floatingCardMaxWidth)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .toolbarBackground(.hidden, for: .tabBar)
        .relocOnChange(of: searchText) { newValue in
            handleSearchTextChange(newValue)
        }
        .relocOnChange(of: isSearchFocused) { focused in
            if focused {
                let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, searchCompleter.suggestions.isEmpty, searchResults.isEmpty {
                    handleSearchTextChange(trimmed)
                }
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            DispatchQueue.main.async {
                executePendingPostPlacesAction()
            }
        }) { sheet in
            switch sheet {
            case .manualCoordinate:
                ManualCoordinateSheet(viewModel: viewModel) { coord in
                    cameraTarget = coord
                }
            case .places:
                PlacesSheet(
                    viewModel: viewModel,
                    onSelect: { coord in
                        cameraTarget = coord
                    },
                    onExportBackup: {
                        pendingPostPlacesAction = .exportBackup
                    },
                    onImportBackup: {
                        pendingPostPlacesAction = .importBackup
                    }
                )
            case .share(let item):
                ActivityShareSheet(url: item.url)
            case .proxyRules:
                AntiSnapbackRulesSheet()
            }
        }
        .onAppear {
            if let coord = viewModel.pendingCameraFocus {
                cameraTarget = coord
                viewModel.pendingCameraFocus = nil
            }
        }
        .relocOnChange(of: pendingCameraFocusKey) { _ in
            if let coord = viewModel.pendingCameraFocus {
                cameraTarget = coord
                viewModel.pendingCameraFocus = nil
            }
        }
        .relocOnChange(of: viewModel.coreLocation.latest) { latest in
            guard pendingFlyToRealLocation, !viewModel.snapshot.isRunning,
                  let latest, latest.isProducedByAccessory != true else { return }
            pendingFlyToRealLocation = false
            cameraTarget = viewModel.toMapCoordinate(
                CLLocationCoordinate2D(latitude: latest.latitude, longitude: latest.longitude)
            )
        }
        .confirmationDialog(L10n.tr("map.stop_confirm.title"), isPresented: $showStopConfirm, titleVisibility: .visible) {
            Button(L10n.tr("map.stop_confirm.button"), role: .destructive) {
                RelocTheme.hapticMedium()
                viewModel.stopAndRestore()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("map.stop_confirm.message"))
        }
    }

    // MARK: - Top Search Bar & Status Row

    private func executePendingPostPlacesAction() {
        guard let action = pendingPostPlacesAction else { return }
        pendingPostPlacesAction = nil
        switch action {
        case .importBackup:
            presentDataImporter()
        case .exportBackup:
            if let url = viewModel.exportBackupArchive() {
                activeSheet = .share(SharedFileItem(url: url))
            }
        }
    }

    private func presentDataImporter() {
        RelocDocumentPicker.present(kind: .backup) { url in
            if viewModel.importDataFile(from: url) {
                RelocTheme.hapticSuccess()
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    performSearch()
                } else {
                    isSearchFocused = true
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(RelocTheme.accent)
                    .frame(width: 24, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            TextField(
                L10n.tr("map.search.placeholder"),
                text: $searchText
            )
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearchFocused)
                .onSubmit { performSearch() }
                .frame(maxWidth: .infinity, minHeight: 44)

            Group {
                if isSearching {
                    ProgressView().controlSize(.small)
                } else if !searchText.isEmpty {
                    Button {
                        clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                            .frame(width: 28, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("map.search.clear"))
                } else {
                    Button {
                        RelocTheme.hapticLight()
                        dismissSearchOverlay()
                        activeSheet = .manualCoordinate
                    } label: {
                        Image(systemName: "number.circle.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                            .frame(width: 28, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("map.search.manual"))
                }
            }
            .frame(width: 28, height: 44)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .contentShape(Capsule())
                .onTapGesture {
                    isSearchFocused = true
                }
        }
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private var statusPillButton: some View {
        Button(action: switchToConfig) {
            HStack(spacing: 6) {
                PulsingStatusDot(
                    color: statusDotColor,
                    isPulsing: viewModel.snapshot.isRunning
                )
                Text(statusPillTitle)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6.5)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7)
            )
            .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var topStatusRow: some View {
        if viewModel.snapshot.isRunning {
            HStack(spacing: 8) {
                statusPillButton
                Spacer(minLength: 4)
                let live = viewModel.currentLiveCoordinateSummary
                HStack(spacing: 5) {
                    Image(systemName: "location.fill")
                        .font(.caption2)
                        .foregroundStyle(RelocTheme.emerald)
                    Text(String(format: "%.4f, %.4f · %.0fm", live.latitude, live.longitude, live.altitude))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .environment(\.layoutDirection, .leftToRight)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
            }
        } else {
            HStack {
                statusPillButton
                Spacer()
            }
        }
    }

    private var rightControlDock: some View {
        VStack(spacing: 10) {
            MapHUDIconButton(systemName: "bookmark.fill") {
                activeSheet = .places
            }
            .accessibilityLabel(L10n.tr("places.title"))

            Menu {
                Section(L10n.tr("map.menu.source")) {
                    ForEach(MapSource.allCases) { source in
                        Button {
                            viewModel.mapSource = source
                        } label: {
                            Label(source.shortTitle, systemImage: viewModel.mapSource == source ? "checkmark" : "globe")
                        }
                    }
                }
                if viewModel.mapSource == .appleNative {
                    Section(L10n.tr("map.menu.style")) {
                        ForEach(MapDisplayStyle.allCases) { style in
                            Button {
                                viewModel.mapStyle = style
                            } label: {
                                Label(style.title, systemImage: viewModel.mapStyle == style ? "checkmark" : "map")
                            }
                        }
                    }
                }
                Section(L10n.tr("map.menu.coordinates")) {
                    Button { activeSheet = .manualCoordinate } label: {
                        Label(L10n.tr("map.menu.manual_input"), systemImage: "number")
                    }
                }
            } label: {
                Image(systemName: "map.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .background(Circle().fill(.regularMaterial))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            .accessibilityLabel(L10n.tr("map.menu.source"))

            MapHUDIconButton(systemName: viewModel.snapshot.isRunning ? "scope" : "location.fill") {
                if viewModel.snapshot.isRunning {
                    pendingFlyToRealLocation = false
                    cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                } else if let real = viewModel.coreLocation.latest,
                          real.isProducedByAccessory != true,
                          abs(real.timestamp.timeIntervalSinceNow) < 60.0 {
                    pendingFlyToRealLocation = false
                    cameraTarget = viewModel.toMapCoordinate(
                        CLLocationCoordinate2D(latitude: real.latitude, longitude: real.longitude)
                    )
                } else {
                    pendingFlyToRealLocation = true
                    viewModel.coreLocation.requestOneShot()
                }
            }
            .accessibilityLabel(viewModel.snapshot.isRunning ? L10n.tr("map.pin.active") : L10n.tr("tab.location"))
        }
    }


    private var statusDotColor: Color {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return RelocTheme.emerald
        case .injectingPendingLock, .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? RelocTheme.amber : RelocTheme.accent
        case .connecting:
            return RelocTheme.amber
        case .idle:
            return RelocTheme.accent
        }
    }

    private var statusPillTitle: String {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return L10n.tr("map.status.confirmed")
        case .injectingPendingLock:
            return viewModel.needsLocationServiceRefresh
                ? L10n.format("map.status.pending_refresh", viewModel.snapshot.packetsAcknowledged)
                : L10n.format("map.status.switching", viewModel.snapshot.packetsAcknowledged)
        case .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? L10n.tr("map.status.auth_refresh") : L10n.tr("map.status.auth_waking")
        case .connecting:
            return L10n.tr("map.status.connecting")
        case .idle:
            return L10n.tr("map.status.idle")
        }
    }

    private var searchCompletionsContent: some View {
        let items = Array(searchCompleter.suggestions.prefix(6).enumerated())
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(items, id: \.element.id) { index, suggestion in
                Button {
                    selectSuggestion(suggestion)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: suggestion.isDirectMapItem ? "mappin.circle.fill" : "magnifyingglass")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(suggestion.isDirectMapItem ? RelocTheme.accent : Color(uiColor: .secondaryLabel))
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(suggestion.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(1)
                                if suggestion.isOSMResult {
                                    Text("OSM")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(RelocTheme.emerald.opacity(0.16), in: Capsule())
                                        .foregroundStyle(RelocTheme.emerald)
                                }
                            }
                            if let subtitle = suggestion.subtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: "arrow.up.backward")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if index < items.count - 1 {
                    Rectangle()
                        .fill(Color(uiColor: .separator).opacity(0.45))
                        .frame(height: 0.5)
                        .padding(.leading, 44)
                }
            }
        }
    }

    private var searchResultsContent: some View {
        let items = Array(searchResults.prefix(6).enumerated())
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(items, id: \.element.id) { index, item in
                Button {
                    applyPlaceResultSelection(item)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.isOSMResult ? "globe" : "mappin.circle.fill")
                            .foregroundStyle(item.isOSMResult ? RelocTheme.emerald : RelocTheme.accent)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(1)
                                if item.isOSMResult {
                                    Text("OSM")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(RelocTheme.emerald.opacity(0.16), in: Capsule())
                                        .foregroundStyle(RelocTheme.emerald)
                                }
                            }
                            if let subtitle = item.address, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if index < items.count - 1 {
                    Rectangle()
                        .fill(Color(uiColor: .separator).opacity(0.45))
                        .frame(height: 0.5)
                        .padding(.leading, 44)
                }
            }
        }
    }

    @ViewBuilder
    private var searchDropdownCard: some View {
        Group {
            if !searchResults.isEmpty {
                ViewThatFits(in: .vertical) {
                    searchResultsContent
                    ScrollView {
                        searchResultsContent
                    }
                }
                .frame(maxHeight: 240)
            } else if !searchCompleter.suggestions.isEmpty {
                ViewThatFits(in: .vertical) {
                    searchCompletionsContent
                    ScrollView {
                        searchCompletionsContent
                    }
                }
                .frame(maxHeight: 240)
            } else if let message = searchStatusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .onTapGesture {}
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.14), radius: 12, y: 6)
    }

    private func interruptedRecoveryBanner(_ record: InterruptedSessionRecord) -> some View {
        HStack(spacing: 10) {
            SettingsIconBadge(systemName: "arrow.counterclockwise", color: RelocTheme.amber)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.tr("map.interrupted.title"))
                    .font(.caption.weight(.bold))
                Text(L10n.format("map.interrupted.subtitle", record.placeName))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(L10n.tr("common.restore")) {
                RelocTheme.hapticMedium()
                viewModel.resumeInterruptedSession()
                cameraTarget = viewModel.activeMapCoordinate
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RelocTheme.amber, in: Capsule())
            .foregroundStyle(.white)

            Button {
                viewModel.dismissInterruptedSession()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(RelocTheme.amber.opacity(0.35), lineWidth: 0.8))
    }

    // MARK: - Bottom Fixed Location Card

    private var sheetGrabber: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.3))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 2)
    }

    private var fixedLocationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sheetGrabber

            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((viewModel.pendingLocation != nil ? RelocTheme.amber : (viewModel.snapshot.isRunning ? RelocTheme.emerald : RelocTheme.accent)).opacity(0.16))
                        .frame(width: 42, height: 42)
                    Image(systemName: viewModel.pendingLocation != nil ? "mappin.and.ellipse" : (viewModel.snapshot.isRunning ? "location.fill" : "mappin.circle.fill"))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(viewModel.pendingLocation != nil ? RelocTheme.amber : (viewModel.snapshot.isRunning ? RelocTheme.emerald : RelocTheme.accent))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(viewModel.selectedPlaceName)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        let hasAddress = !viewModel.selectedPlaceAddress.isEmpty
                        Text(hasAddress
                             ? viewModel.selectedPlaceAddress
                             : String(format: "%.5f, %.5f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .environment(\.layoutDirection, hasAddress ? (L10n.isRTL ? .rightToLeft : .leftToRight) : .leftToRight)
                        Button {
                            let text = "\(viewModel.selectedPlaceName) (\(String(format: "%.6f, %.6f, %.1fm", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude, viewModel.inspectedLocation.altitude)))"
                            UIPasteboard.general.string = text
                            RelocTheme.hapticLight()
                            copiedAddressToast = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedAddressToast = false }
                        } label: {
                            Image(systemName: copiedAddressToast ? "checkmark.circle.fill" : "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(copiedAddressToast ? RelocTheme.emerald : RelocTheme.accent)
                        }
                    }
                    HStack(spacing: 6) {
                        Button {
                            RelocTheme.hapticLight()
                            activeSheet = .manualCoordinate
                        } label: {
                            HStack(spacing: 3) {
                                if viewModel.isResolvingAltitude {
                                    ProgressView().controlSize(.mini)
                                    Text(L10n.tr("map.altitude.resolving"))
                                } else {
                                    Group {
                                        if #available(iOS 16.1, *) {
                                            Image(systemName: "mountain.2.fill")
                                        } else {
                                            Image(systemName: "arrow.up.and.down")
                                        }
                                    }
                                    .font(.system(size: 9, weight: .semibold))
                                    Text(L10n.format("map.altitude.value", viewModel.inspectedLocation.altitude))
                                        .monospacedDigit()
                                }
                            }
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(RelocTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(RelocTheme.accent.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Text(String(format: "%.5f, %.5f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .environment(\.layoutDirection, .leftToRight)

                        if let distMeters = viewModel.distanceFromRealLocationMeters {
                            distanceFromRealPill(distMeters)
                        }
                    }
                }

                Spacer()

                Button {
                    RelocTheme.hapticLight()
                    viewModel.toggleFavoriteForInspected()
                } label: {
                    Image(systemName: viewModel.isCurrentInspectedFavorite ? "heart.fill" : "heart")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(viewModel.isCurrentInspectedFavorite ? .pink : .secondary)
                        .frame(width: 34, height: 34)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }

                if viewModel.pendingLocation != nil {
                    Button {
                        viewModel.clearPendingSelection()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(Color.secondary.opacity(0.12), in: Circle())
                    }
                }
            }

            if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
                HStack(spacing: 8) {
                    Image(systemName: "location.slash.fill").foregroundStyle(RelocTheme.crimson)
                    Text(L10n.tr("map.permission.denied")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.crimson, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.isLocationReducedAccuracy {
                HStack(spacing: 8) {
                    Image(systemName: "scope").foregroundStyle(RelocTheme.amber)
                    Text(L10n.tr("map.permission.reduced")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.amber, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.snapshot.isRunning {
                liveTriggerStatusBanner
            } else if viewModel.isRestoringRealLocation {
                restoreLocationStatusBanner
            } else if viewModel.realLocationRestoredNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(RelocTheme.emerald)
                    Text(L10n.tr("map.restored.notice"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RelocTheme.emerald)
                    Spacer()
                }
                .padding(10)
                .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let err = viewModel.snapshot.lastError {
                Text(L10n.format("map.last_error", err))
                    .font(.caption)
                    .foregroundStyle(RelocTheme.crimson)
                    .lineLimit(2)
            } else if viewModel.isInspectedLocationDistant, let distMeters = viewModel.distanceFromRealLocationMeters {
                distantLocationWarningBanner(distMeters)
            }

            HStack(spacing: 10) {
                if viewModel.snapshot.isRunning {
                    if viewModel.pendingLocation != nil {
                        RelocPrimaryButton(
                            title: L10n.tr("map.button.update_location"),
                            systemImage: "paperplane.fill",
                            gradient: RelocTheme.accentGradient
                        ) {
                            viewModel.applyPendingLocationUpdate()
                        }
                    }
                    RelocPrimaryButton(
                        title: L10n.tr("map.button.stop_restore"),
                        systemImage: "stop.fill",
                        gradient: RelocTheme.crimsonGradient
                    ) {
                        showStopConfirm = true
                    }
                } else {
                    RelocPrimaryButton(
                        title: L10n.tr("map.button.start"),
                        systemImage: "paperplane.fill",
                        gradient: RelocTheme.accentGradient,
                        disabled: !viewModel.canStartSession
                    ) {
                        viewModel.start(mode: .send)
                    }
                }
            }
        }
        .relocGlassCard(cornerRadius: 24, padding: 15)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.clear)
                .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .onTapGesture {}
        }
    }

    private func distanceFromRealPill(_ meters: Double) -> some View {
        let distant = meters > 15_000.0
        return HStack(spacing: 3) {
            Image(systemName: distant ? "exclamationmark.triangle.fill" : "ruler")
                .font(.system(size: 8.5, weight: .bold))
            Text(RouteGeometry.formatDistance(meters))
                .monospacedDigit()
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(distant ? RelocTheme.amber : .secondary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background((distant ? RelocTheme.amber.opacity(0.16) : Color.secondary.opacity(0.12)), in: Capsule())
    }

    private func distantLocationWarningBanner(_ meters: Double) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "airplane.circle.fill")
                .foregroundStyle(RelocTheme.amber)
            Text(L10n.format("map.distant.warning", RouteGeometry.formatDistance(meters)))
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(L10n.tr("map.distant.rules_button")) {
                RelocTheme.hapticLight()
                activeSheet = .proxyRules
            }
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RelocTheme.amber.opacity(0.18), in: Capsule())
            .foregroundStyle(RelocTheme.amber)
            .buttonStyle(.plain)
        }
        .padding(9)
        .background(RelocTheme.amber.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Distance Pills


    @ViewBuilder
    private var restoreLocationStatusBanner: some View {
        if viewModel.needsRestoreLocationRefresh {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(RelocTheme.amber)
                    Text(L10n.tr("map.restore.banner.stale"))
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                Button {
                    RelocTheme.hapticMedium()
                    viewModel.launchOneTapRestoreRefresh()
                } label: {
                    Label(L10n.tr("map.restore.banner.button"), systemImage: "pip.enter")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tr("map.restore.banner.working"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.tr("map.restore.banner.refresh_now")) {
                    RelocTheme.hapticLight()
                    viewModel.launchOneTapRestoreRefresh()
                }
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                .foregroundStyle(RelocTheme.accent)
            }
            .padding(9)
            .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    @ViewBuilder
    private var liveTriggerStatusBanner: some View {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(RelocTheme.emerald)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("map.live.confirmed.title"))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(RelocTheme.emerald)
                    Text(L10n.tr("map.live.confirmed.subtitle"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(10)
            .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .injectingPendingLock where viewModel.needsLocationServiceRefresh,
             .waitingSubscription where viewModel.needsLocationServiceRefresh:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "bolt.circle.fill").foregroundStyle(RelocTheme.amber)
                    Text(
                        viewModel.injectionPhase == .waitingSubscription
                            ? L10n.tr("map.live.waiting_sub.detail")
                            : (viewModel.isDistantFromRealLocation
                                ? L10n.tr("map.live.pending_lock.distant_detail")
                                : L10n.tr("map.live.pending_lock.detail"))
                    )
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                HStack(spacing: 8) {
                    Button {
                        RelocTheme.hapticMedium()
                        viewModel.launchOneTapLocationRefresh()
                    } label: {
                        Label(L10n.tr("map.live.refresh_button"), systemImage: "pip.enter")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    Button {
                        RelocTheme.hapticLight()
                        viewModel.retryAutoLock()
                    } label: {
                        Text(L10n.tr("common.retry"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.primary)
                    }
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        default:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(
                    viewModel.injectionPhase == .connecting
                        ? L10n.tr("map.live.connecting")
                        : (viewModel.injectionPhase == .waitingSubscription
                            ? L10n.tr("map.live.waking_sub")
                            : L10n.tr("map.live.injecting"))
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                Spacer()
                if viewModel.snapshot.authenticated {
                    Button(L10n.tr("map.live.force_refresh")) {
                        RelocTheme.hapticLight()
                        viewModel.launchOneTapLocationRefresh()
                    }
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(RelocTheme.accent)
                }
            }
            .padding(9)
            .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    // MARK: - Search Action

    private func handleMapTap(_ coord: CLLocationCoordinate2D) {
        if isSearchFocused || hasSearchDropdown {
            dismissSearchOverlay()
            return
        }
        RelocTheme.hapticLight()
        viewModel.selectLocationFromMap(coord)
    }

    private func clearSearch() {
        searchGeneration += 1
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = false
        searchText = ""
        searchResults = []
        searchStatusMessage = nil
        searchCompleter.clear()
    }

    private func dismissSearchOverlay() {
        searchGeneration += 1
        isSearchFocused = false
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = false
        searchStatusMessage = nil
        searchResults = []
        searchCompleter.clear()
    }

    static func formattedAddress(for item: MKMapItem) -> String? {
        if let title = item.placemark.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title != item.name {
            return title
        }
        let parts = [
            item.placemark.administrativeArea,
            item.placemark.locality,
            item.placemark.subLocality,
            item.placemark.thoroughfare,
            item.placemark.subThoroughfare
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts.joined(separator: " ")
        }
        let coord = item.placemark.coordinate
        return String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
    }

    private func searchErrorDescription(for error: Error?) -> String {
        if let mkError = error as? MKError {
            switch mkError.code {
            case .placemarkNotFound:
                return L10n.tr("map.search.error.not_found")
            case .loadingThrottled:
                return L10n.tr("map.search.error.throttled")
            default:
                return L10n.tr("map.search.error.network")
            }
        }
        return error != nil ? L10n.tr("map.search.error.network") : L10n.tr("map.search.error.not_found")
    }

    private func parseCoordinateInput(_ input: String) -> (lat: Double, lon: Double, alt: Double?)? {
        let normalized = L10n.normalizeNumericString(input)
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "،", with: ",")
        let parts = normalized.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 || parts.count == 3,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) else {
            return nil
        }
        if parts.count == 3 {
            let altToken = parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "mMم "))
            guard let alt = Double(altToken), alt.isFinite, (-500.0...50_000.0).contains(alt) else {
                return nil
            }
            return (lat, lon, alt)
        }
        return (lat, lon, nil)
    }

    private func handleSearchTextChange(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        searchStatusMessage = nil
        if !searchResults.isEmpty {
            searchResults = []
        }
        guard !trimmed.isEmpty, parseCoordinateInput(trimmed) == nil else {
            searchCompleter.clear()
            return
        }
        searchCompleter.update(query: trimmed, region: currentSearchRegion)
    }

    private static func makePlaceSearchResult(from item: MKMapItem, index: Int) -> PlaceSearchResult {
        let coord = item.placemark.coordinate
        let title = item.name ?? L10n.tr("map.unknown_place")
        return PlaceSearchResult(
            id: "mk-\(index)-\(title)-\(coord.latitude)-\(coord.longitude)",
            name: title,
            address: formattedAddress(for: item),
            latitude: coord.latitude,
            longitude: coord.longitude,
            isoCountryCode: item.placemark.isoCountryCode,
            isPureWGS84: false,
            isOSMResult: false
        )
    }

    private func applyPlaceResultSelection(_ result: PlaceSearchResult) {
        RelocTheme.hapticLight()
        searchGeneration += 1
        isSearchFocused = false
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = false
        searchStatusMessage = nil
        searchCompleter.clear()
        let coord = result.coordinate
        viewModel.selectSearchResultCoordinate(
            coord,
            isoCountryCode: result.isoCountryCode,
            isPureWGS84: result.isPureWGS84,
            name: result.name,
            address: result.address
        )
        cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
        searchResults = []
        searchText = ""
    }

    private func selectSuggestion(_ suggestion: LocationSearchSuggestion) {
        switch suggestion {
        case .place(let result):
            applyPlaceResultSelection(result)
        case .completion(let completion, _):
            selectCompletion(completion)
        }
    }

    private func selectCompletion(_ completion: MKLocalSearchCompletion) {
        RelocTheme.hapticLight()
        isSearchFocused = false
        activeSearch?.cancel()
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = true
        searchStatusMessage = nil
        searchResults = []
        searchCompleter.clear()

        let req = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: req)
        activeSearch = search
        let fallbackQuery = [completion.title, completion.subtitle].filter { !$0.isEmpty }.joined(separator: " ")
        let regionSnapshot = currentSearchRegion
        search.start { response, error in
            Task { @MainActor in
                guard activeSearch === search else { return }
                activeSearch = nil
                let items = response?.mapItems ?? []
                let mapped = items.enumerated().map { Self.makePlaceSearchResult(from: $1, index: $0) }
                if let first = mapped.first, mapped.count == 1 || !completion.subtitle.isEmpty {
                    isSearching = false
                    applyPlaceResultSelection(first)
                } else if !mapped.isEmpty {
                    isSearching = false
                    searchResults = mapped
                } else {
                    runNominatimFallbackSearch(query: fallbackQuery, region: regionSnapshot, originalError: error)
                }
            }
        }
    }

    private func performSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearchFocused = false
        searchStatusMessage = nil
        searchCompleter.clear()

        if let coord = parseCoordinateInput(trimmed) {
            let loc = TargetLocation(
                latitude: coord.lat,
                longitude: coord.lon,
                altitude: coord.alt ?? viewModel.inspectedLocation.altitude
            )
            viewModel.selectWGSLocation(loc, resolveAltitude: coord.alt == nil)
            cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
            searchResults = []
            searchText = ""
            return
        }

        searchGeneration += 1
        activeSearch?.cancel()
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = true
        let regionSnapshot = currentSearchRegion
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        req.region = regionSnapshot
        let search = MKLocalSearch(request: req)
        activeSearch = search
        search.start { response, error in
            Task { @MainActor in
                guard activeSearch === search else { return }
                activeSearch = nil
                let items = response?.mapItems ?? []
                let mapped = items.enumerated().map { Self.makePlaceSearchResult(from: $1, index: $0) }
                if !mapped.isEmpty {
                    isSearching = false
                    searchResults = mapped
                } else {
                    runNominatimFallbackSearch(query: trimmed, region: regionSnapshot, originalError: error)
                }
            }
        }
    }

    private func runNominatimFallbackSearch(query: String, region: MKCoordinateRegion, originalError: Error?) {
        activeNominatimSearchTask?.cancel()
        searchGeneration += 1
        let gen = searchGeneration
        activeNominatimSearchTask = Task { @MainActor in
            defer {
                if searchGeneration == gen {
                    isSearching = false
                }
            }
            let osmResults = await NominatimSearchClient.search(query: query, region: region, limit: 6)
            guard !Task.isCancelled, searchGeneration == gen else { return }
            if !osmResults.isEmpty {
                searchResults = osmResults
            } else {
                searchResults = []
                searchStatusMessage = searchErrorDescription(for: originalError)
            }
        }
    }
}

// MARK: - Live Viewport-Scoped Location Search Completer

private enum LocationSearchSuggestion: Identifiable {
    case completion(MKLocalSearchCompletion, Int)
    case place(PlaceSearchResult)

    var id: String {
        switch self {
        case .completion(let c, let idx):
            return "c-\(idx)-\(c.title)-\(c.subtitle)"
        case .place(let p):
            return p.id
        }
    }

    var isDirectMapItem: Bool {
        if case .place = self { return true }
        return false
    }

    var isOSMResult: Bool {
        if case .place(let p) = self { return p.isOSMResult }
        return false
    }

    var title: String {
        switch self {
        case .completion(let c, _): return c.title
        case .place(let p): return p.name
        }
    }

    var subtitle: String? {
        switch self {
        case .completion(let c, _):
            let trimmed = c.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .place(let p):
            return p.address
        }
    }
}

@MainActor
private final class LocationSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [LocationSearchSuggestion] = []

    private let completer = MKLocalSearchCompleter()
    private var debounceTask: Task<Void, Never>?
    private var fallbackTask: Task<Void, Never>?
    private var nominatimFallbackTask: Task<Void, Never>?
    private var fallbackSearch: MKLocalSearch?
    private var activeQuery = ""
    private var activeRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.334606, longitude: -122.009102),
        span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
    )
    private var completerRespondedForActiveQuery = false

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(query: String, region: MKCoordinateRegion) {
        debounceTask?.cancel()
        fallbackTask?.cancel()
        nominatimFallbackTask?.cancel()
        nominatimFallbackTask = nil
        fallbackSearch?.cancel()
        fallbackSearch = nil

        activeQuery = query
        activeRegion = region
        completerRespondedForActiveQuery = false

        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            self.completer.region = region
            self.completer.queryFragment = query
            self.scheduleFallbackSearch(for: query, region: region, delayNanoseconds: 420_000_000)
        }
    }

    func clear() {
        debounceTask?.cancel()
        debounceTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        nominatimFallbackTask?.cancel()
        nominatimFallbackTask = nil
        fallbackSearch?.cancel()
        fallbackSearch = nil
        activeQuery = ""
        completerRespondedForActiveQuery = false
        if !completer.queryFragment.isEmpty {
            completer.queryFragment = ""
        }
        if !suggestions.isEmpty {
            suggestions = []
        }
    }

    private func scheduleFallbackSearch(for query: String, region: MKCoordinateRegion, delayNanoseconds: UInt64) {
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            if self.completerRespondedForActiveQuery && !self.suggestions.isEmpty {
                return
            }
            self.runFallbackLocalSearch(query: query, region: region)
        }
    }

    private func runFallbackLocalSearch(query: String, region: MKCoordinateRegion) {
        fallbackSearch?.cancel()
        nominatimFallbackTask?.cancel()
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        req.region = region
        let search = MKLocalSearch(request: req)
        fallbackSearch = search
        search.start { [weak self] response, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.fallbackSearch === search,
                      self.activeQuery == query else { return }
                self.fallbackSearch = nil
                guard !(self.completerRespondedForActiveQuery && !self.suggestions.isEmpty) else { return }
                let items = response?.mapItems ?? []
                if !items.isEmpty {
                    self.suggestions = items.prefix(6).enumerated().map { idx, item in
                        let coord = item.placemark.coordinate
                        let title = item.name ?? L10n.tr("map.unknown_place")
                        return .place(PlaceSearchResult(
                            id: "mk-fb-\(idx)-\(title)-\(coord.latitude)-\(coord.longitude)",
                            name: title,
                            address: MapPickerView.formattedAddress(for: item),
                            latitude: coord.latitude,
                            longitude: coord.longitude,
                            isoCountryCode: item.placemark.isoCountryCode,
                            isPureWGS84: false,
                            isOSMResult: false
                        ))
                    }
                } else {
                    self.runNominatimFallback(query: query, region: region)
                }
            }
        }
    }

    private func runNominatimFallback(query: String, region: MKCoordinateRegion) {
        nominatimFallbackTask?.cancel()
        nominatimFallbackTask = Task { [weak self] in
            let osmResults = await NominatimSearchClient.search(query: query, region: region, limit: 6)
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            guard !(self.completerRespondedForActiveQuery && !self.suggestions.isEmpty) else { return }
            if !osmResults.isEmpty {
                self.suggestions = osmResults.map { .place($0) }
            }
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        let fragment = completer.queryFragment
        Task { @MainActor [weak self] in
            guard let self, !self.activeQuery.isEmpty, fragment == self.activeQuery else { return }
            if !results.isEmpty {
                self.completerRespondedForActiveQuery = true
                self.fallbackTask?.cancel()
                self.nominatimFallbackTask?.cancel()
                self.nominatimFallbackTask = nil
                self.fallbackSearch?.cancel()
                self.fallbackSearch = nil
                self.suggestions = results.prefix(6).enumerated().map { .completion($1, $0) }
            } else {
                self.scheduleFallbackSearch(for: self.activeQuery, region: self.activeRegion, delayNanoseconds: 0)
            }
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let fragment = completer.queryFragment
        Task { @MainActor [weak self] in
            guard let self, !self.activeQuery.isEmpty, fragment == self.activeQuery else { return }
            self.scheduleFallbackSearch(for: self.activeQuery, region: self.activeRegion, delayNanoseconds: 0)
        }
    }
}

// MARK: - Interactive MKMapView Wrapper

private struct InteractiveMKMapView: UIViewRepresentable {
    let activeCoordinate: CLLocationCoordinate2D
    var activeHeadingDegrees: Double? = nil
    let isSessionRunning: Bool
    let pendingCoordinate: CLLocationCoordinate2D?
    let mapStyle: MapDisplayStyle
    @Binding var cameraTarget: CLLocationCoordinate2D?
    let onTapCoordinate: (CLLocationCoordinate2D) -> Void
    var onRegionChange: ((MKCoordinateRegion) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapCoordinate: onTapCoordinate, onRegionChange: onRegionChange)
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        mapView.showsScale = true

        let doubleTap = UITapGestureRecognizer(target: nil, action: nil)
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = context.coordinator
        context.coordinator.doubleTapRecognizer = doubleTap
        mapView.addGestureRecognizer(doubleTap)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        tap.require(toFail: doubleTap)
        context.coordinator.singleTapRecognizer = tap
        mapView.addGestureRecognizer(tap)

        applyMapStyle(to: mapView)

        let activeAnn = TaggedAnnotation(kind: .active)
        activeAnn.coordinate = activeCoordinate
        activeAnn.title = L10n.tr("map.pin.active")
        mapView.addAnnotation(activeAnn)
        context.coordinator.activeAnnotation = activeAnn

        let region = MKCoordinateRegion(
            center: activeCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        )
        mapView.setRegion(region, animated: false)
        if let onRegionChange {
            DispatchQueue.main.async {
                onRegionChange(region)
            }
        }
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.onTapCoordinate = onTapCoordinate
        context.coordinator.onRegionChange = onRegionChange
        context.coordinator.isSessionRunning = isSessionRunning

        applyMapStyle(to: mapView)

        if let activeAnn = context.coordinator.activeAnnotation {
            let activeTitle = L10n.tr("map.pin.active")
            if activeAnn.title != activeTitle {
                activeAnn.title = activeTitle
            }
            if abs(activeAnn.coordinate.latitude - activeCoordinate.latitude) > 1e-9 ||
               abs(activeAnn.coordinate.longitude - activeCoordinate.longitude) > 1e-9 {
                activeAnn.coordinate = activeCoordinate
            }
            if let markerView = mapView.view(for: activeAnn) as? MKMarkerAnnotationView {
                markerView.markerTintColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
            }
        } else {
            let activeAnn = TaggedAnnotation(kind: .active)
            activeAnn.coordinate = activeCoordinate
            activeAnn.title = L10n.tr("map.pin.active")
            mapView.addAnnotation(activeAnn)
            context.coordinator.activeAnnotation = activeAnn
        }

        if let pending = pendingCoordinate {
            let pendingTitle = L10n.tr("map.pin.pending")
            if let existing = context.coordinator.pendingAnnotation {
                if existing.title != pendingTitle {
                    existing.title = pendingTitle
                }
                if abs(existing.coordinate.latitude - pending.latitude) > 1e-9 ||
                   abs(existing.coordinate.longitude - pending.longitude) > 1e-9 {
                    existing.coordinate = pending
                }
            } else {
                let ann = TaggedAnnotation(kind: .pending)
                ann.coordinate = pending
                ann.title = pendingTitle
                mapView.addAnnotation(ann)
                context.coordinator.pendingAnnotation = ann
            }
        } else if let existing = context.coordinator.pendingAnnotation {
            mapView.removeAnnotation(existing)
            context.coordinator.pendingAnnotation = nil
        }

        if let target = cameraTarget {
            let region = MKCoordinateRegion(
                center: target,
                span: mapView.region.span.latitudeDelta > 0.25
                    ? MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
                    : mapView.region.span
            )
            mapView.setRegion(region, animated: true)
            DispatchQueue.main.async {
                cameraTarget = nil
            }
        }
    }

    private func applyMapStyle(to mapView: MKMapView) {
        let targetType: MKMapType
        switch mapStyle {
        case .standard: targetType = .standard
        case .satellite: targetType = .satellite
        case .hybrid: targetType = .hybrid
        }
        if mapView.mapType != targetType {
            mapView.mapType = targetType
        }
    }

    final class TaggedAnnotation: MKPointAnnotation {
        enum Kind { case active, pending }
        let kind: Kind
        init(kind: Kind) {
            self.kind = kind
            super.init()
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var onTapCoordinate: (CLLocationCoordinate2D) -> Void
        var onRegionChange: ((MKCoordinateRegion) -> Void)?
        weak var doubleTapRecognizer: UITapGestureRecognizer?
        weak var singleTapRecognizer: UITapGestureRecognizer?
        var isSessionRunning = false
        var activeAnnotation: TaggedAnnotation?
        var pendingAnnotation: TaggedAnnotation?

        init(
            onTapCoordinate: @escaping (CLLocationCoordinate2D) -> Void,
            onRegionChange: ((MKCoordinateRegion) -> Void)?
        ) {
            self.onTapCoordinate = onTapCoordinate
            self.onRegionChange = onRegionChange
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === singleTapRecognizer {
                var currentView = touch.view
                while let v = currentView {
                    if v is MKAnnotationView {
                        return false
                    }
                    currentView = v.superview
                }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === doubleTapRecognizer || otherGestureRecognizer === doubleTapRecognizer
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            onTapCoordinate(coord)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let region = mapView.region
            DispatchQueue.main.async { [weak self] in
                self?.onRegionChange?(region)
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let tagged = annotation as? TaggedAnnotation else { return nil }
            let id = tagged.kind == .active ? "reloc.active" : "reloc.pending"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.displayPriority = .required
            if tagged.kind == .active {
                view.markerTintColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
                view.glyphImage = UIImage(systemName: "location.fill")
            } else {
                view.markerTintColor = UIColor(RelocTheme.amber)
                view.glyphImage = UIImage(systemName: "mappin")
            }
            return view
        }
    }
}


private enum ManualCoordinateDatum: String, CaseIterable, Identifiable {
    case wgs84
    case gcj02

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wgs84: return L10n.tr("manual.datum.wgs84")
        case .gcj02: return L10n.tr("manual.datum.gcj02")
        }
    }
}

private struct ManualCoordinateSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    let onApply: (CLLocationCoordinate2D) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var datum: ManualCoordinateDatum = .wgs84
    @State private var latText = ""
    @State private var lonText = ""
    @State private var altText = ""
    @State private var favoriteName = ""

    private var parsedCoordinate: (lat: Double, lon: Double, alt: Double, autoAltitude: Bool)? {
        guard let lat = L10n.parseDouble(latText),
              let lon = L10n.parseDouble(lonText),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            return nil
        }
        let trimmedAlt = altText.trimmingCharacters(in: .whitespaces)
        if trimmedAlt.isEmpty {
            return (lat, lon, viewModel.inspectedLocation.altitude, true)
        }
        guard let alt = L10n.parseDouble(trimmedAlt), alt.isFinite, (-500.0...50_000.0).contains(alt) else {
            return nil
        }
        return (lat, lon, alt, false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.tr("manual.datum.label"), selection: $datum) {
                        ForEach(ManualCoordinateDatum.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    TextField(L10n.tr("manual.lat.placeholder"), text: $latText)
                        .keyboardType(.numbersAndPunctuation)
                        .environment(\.layoutDirection, .leftToRight)
                    TextField(L10n.tr("manual.lon.placeholder"), text: $lonText)
                        .keyboardType(.numbersAndPunctuation)
                        .environment(\.layoutDirection, .leftToRight)
                    TextField(L10n.tr("manual.alt.placeholder"), text: $altText)
                        .keyboardType(.numbersAndPunctuation)
                        .environment(\.layoutDirection, .leftToRight)
                } header: {
                    Text(L10n.tr("manual.section.header"))
                } footer: {
                    if parsedCoordinate == nil {
                        Text(L10n.tr("manual.footer.invalid"))
                            .foregroundStyle(RelocTheme.crimson)
                    } else if datum == .gcj02 {
                        Text(L10n.tr("manual.footer.gcj02_hint"))
                    } else {
                        Text(L10n.tr("manual.footer.hint"))
                    }
                }

                Section(L10n.tr("manual.favorite.header")) {
                    TextField(L10n.tr("manual.favorite.placeholder"), text: $favoriteName)
                }
            }
            .navigationTitle(L10n.tr("manual.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("common.apply")) {
                        guard let parsed = parsedCoordinate else { return }
                        let wgs: CLLocationCoordinate2D = datum == .gcj02
                            ? CoordinateTransform.gcj02ToWGS84(lat: parsed.lat, lon: parsed.lon)
                            : CLLocationCoordinate2D(latitude: parsed.lat, longitude: parsed.lon)
                        let trimmedName = favoriteName.trimmingCharacters(in: .whitespaces)
                        viewModel.selectWGSLocation(
                            TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: parsed.alt),
                            name: trimmedName.isEmpty ? nil : trimmedName,
                            resolveAltitude: parsed.autoAltitude
                        )
                        if !trimmedName.isEmpty {
                            viewModel.saveCurrentAsFavorite(name: trimmedName)
                        }
                        onApply(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
                        dismiss()
                    }
                    .disabled(parsedCoordinate == nil)
                }
            }
            .relocOnChange(of: datum) { newDatum in
                guard let lat = L10n.parseDouble(latText),
                      let lon = L10n.parseDouble(lonText),
                      lat.isFinite, lon.isFinite,
                      (-90.0...90.0).contains(lat),
                      (-180.0...180.0).contains(lon) else { return }
                let converted: CLLocationCoordinate2D = newDatum == .gcj02
                    ? CoordinateTransform.wgs84ToGCJ02(lat: lat, lon: lon)
                    : CoordinateTransform.gcj02ToWGS84(lat: lat, lon: lon)
                latText = String(format: "%.6f", converted.latitude)
                lonText = String(format: "%.6f", converted.longitude)
            }
            .onAppear {
                datum = .wgs84
                let loc = viewModel.inspectedLocation
                latText = String(format: "%.6f", loc.latitude)
                lonText = String(format: "%.6f", loc.longitude)
                altText = String(format: "%.1f", loc.altitude)
            }
        }
    }
}

struct SharedFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
