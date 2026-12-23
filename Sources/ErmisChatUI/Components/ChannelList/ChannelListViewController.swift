//
// Copyright 2025 Ermis Inc.
//

import ErmisChat
import UIKit
import Combine

/// A `UIViewController` subclass  that shows list of channels.
@available(iOSApplicationExtension, unavailable)
open class ChannelListViewController: _ViewController,
                                      UICollectionViewDelegate,
                                      ChannelListControllerDelegate,
                                      UIProvider,
                                      SwipeableViewDelegate {
    /// The data of the channel list.
    public var channels: [Channel] {
        return dataSource?.snapshot().itemIdentifiers ?? []
    }

    /// DiffirenceDataSource
    public var dataSource: UICollectionViewDiffableDataSource<String, Channel>?

    /// The `ChannelListController` instance that provides channels data.
    public var controller: ChannelListController!

    private var isPaginatingChannels: Bool = false

    /// A boolean value that determines if the chat channel list view states are shown and handled by the SDK.
    open var isChannelListStatesEnabled: Bool {
        components.isChannelListStatesEnabled
    }

    open private(set) lazy var loadingIndicator: UIActivityIndicatorView = {
        return UIActivityIndicatorView(style: .large).withoutAutoresizingMaskConstraints

    }()

    /// A router object responsible for handling navigation actions of this view controller.
    open lazy var router: ChannelListRouter = components
        .channelListRouter
        .init(rootViewController: self)

    /// The `UICollectionViewLayout` that used by `ChannelListCollectionView`.
    open private(set) lazy var collectionViewLayout: UICollectionViewLayout = components
        .channelListLayout.init()

    /// The `UICollectionView` instance that displays channel list.
    open private(set) lazy var collectionView: UICollectionView =
    UICollectionView(frame: .zero, collectionViewLayout: collectionViewLayout)
        .withoutAutoresizingMaskConstraints
        .withAccessibilityIdentifier(identifier: "collectionView")

    /// The view that is displayed when there are no channels on the list, i.e. when is on empty state.
    open private(set) lazy var emptyView: ChannelListEmptyView = {
        components.channelListEmptyView.init()
            .withoutAutoresizingMaskConstraints
    }()

    /// View which will be shown at the bottom when an error occurs when fetching either local or remote channels.
    /// This view has an action to retry the channel loading.
    open private(set) lazy var channelListErrorView: ChannelListErrorView = {
        let view = components.channelListErrorView.init()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = true
        return view
    }()

    /// View that shows when loading the Channel list.
    open private(set) lazy var channelListLoadingView: ChannelListLoadingView = components
        .channelListLoadingView
        .init()
        .withoutAutoresizingMaskConstraints

    /// The `CurrentUserAvatarView` instance used for displaying avatar of the current user.
    open private(set) lazy var userAvatarView: CurrentUserAvatarView = components
        .currentUserAvatarView.init(avatarStyle: .circular)
        .withoutAutoresizingMaskConstraints

    /// The `OngoingCallView` instance show when have ongoing call.
    open private(set) lazy var ongoingCallView = components
        .ongoingCallVIew
        .init()
        .withoutAutoresizingMaskConstraints

    open var shouldShowOngoingCallView: Bool {
        return false
    }

    /// Reuse identifier of separator
    open var separatorReuseIdentifier: String { "CellSeparatorIdentifier" }

    /// Currently there are some performance problems in the Channel List which
    /// is impacting the message list performance as well, so we skip channel list
    /// updates when the channel list is not visible in the window.
    private(set) var skippedRendering = false
    private(set) var skipChannelUpdates = true
    /// Flag to check when channel list is reloading or not.
    private(set) var isReloadingChannelList = false
    /// Has pending reload channel list or not, if has reloaded channel.
    private var hasPendingReloadChannels = false
    /// List of user has fetch info
    private var userIdsHasFetchedInfo: Set<String> = []
    ///
    private var isFetchingMissingUserInfo: Bool = false
    private weak var userInfoController: ChannelListController?

    private lazy var cancelBags: Set<AnyCancellable> = []
    private let listViewTraceId = UUID().uuidString.lowercased()
    private let listViewTraceStarted = ProcessInfo.processInfo.systemUptime

    private func traceListView(_ stage: String) {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - listViewTraceStarted) * 1000)
        log.info("channel_list_view scope=channels stage=\(stage) request_id=\(listViewTraceId) count=\(channels.count) elapsed_ms=\(elapsed)", subsystems: .mls)
        if stage == "bound" {
            let members = channels.flatMap { $0.lastActiveMembers }.filter { $0.userId != controller.client.currentUserId }
            let total = Set(members.map { $0.userId }).count
            let named = Set(members.filter { !($0.name?.isEmpty ?? true) }.map { $0.userId }).count
            log.info("user_profile_view scope=channels stage=bound request_id=\(listViewTraceId) count=\(total) loaded=\(named) elapsed_ms=\(elapsed)", subsystems: .mls)
        }
    }

    /// A component responsible to handle when to load new channels.
    private lazy var viewPaginationHandler: ViewPaginationHandling = {
        ScrollViewPaginationHandler(scrollView: collectionView)
    }()

    /// Create a new `ChannelListViewController`
    /// - Parameters:
    ///   - controller: Your created `ChannelListController` with required query
    ///   - storyboard: The storyboard to instantiate your `ViewController` from
    ///   - storyboardId: The `storyboardId` that is set in your `UIStoryboard` reference
    /// - Returns: A newly created `ChannelListViewController`
    public static func make(
        with controller: ChannelListController,
        storyboard: UIStoryboard? = nil,
        storyboardId: String? = nil
    ) -> Self {
        var channelListVC: Self!

        // Check if we have a UIStoryboard and/or StoryboardId
        if let storyboardId = storyboardId, let storyboard = storyboard {
            // Safely unwrap the ViewController from the Storyboard
            guard let localViewControllerFromStoryboard = storyboard
                .instantiateViewController(withIdentifier: storyboardId) as? Self else {
                fatalError("Failed to load from UIStoryboard, please check your storyboardId and/or UIStoryboard reference.")
            }
            channelListVC = localViewControllerFromStoryboard
        } else {
            channelListVC = Self()
        }

        // Set the Controller on the ViewController
        channelListVC.controller = controller

        // Return the newly created ChannelListViewController
        return channelListVC
    }

    override open func setUp() {
        super.setUp()
        setupDiffableDataSource()
        controller.delegate = self
        controller.synchronize()
        collectionView.contentInsetAdjustmentBehavior = .automatic
        collectionView.register(
            components.channelListCell.self,
            forCellWithReuseIdentifier: components.channelListCell.reuseIdentifier
        )

        collectionView.register(
            components.channelCellSeparator,
            forSupplementaryViewOfKind: ListCollectionViewLayout.separatorKind,
            withReuseIdentifier: separatorReuseIdentifier
        )

//        collectionView.dataSource = self
        collectionView.delegate = self

        userAvatarView.controller = controller.client.currentUserController()
        userAvatarView.addTarget(self, action: #selector(didTapOnCurrentUserAvatar), for: .touchUpInside)

        channelListErrorView.refreshButtonAction = { [weak self] in
            self?.controller.synchronize()
            self?.channelListErrorView.hide()
        }

        viewPaginationHandler.bottomThreshold = 800
        viewPaginationHandler.onNewBottomPage = { [weak self] in
            self?.loadMoreChannels()
        }

        let searchType = components.channelListSearchType
        let searchController = searchType?.makeSearchController(with: self)
        navigationItem.searchController = searchController
        navigationItem.searchController?.searchBar.placeholder = L10n.ChannelList.search

        navigationItem.backButtonTitle = ""
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: userAvatarView)

        if let flowLayout = collectionViewLayout as? ListCollectionViewLayout {
            flowLayout.itemSize = UICollectionViewFlowLayout.automaticSize
            flowLayout.estimatedItemSize = .init(
                width: collectionView.bounds.width,
                height: 64
            )
        }

        reloadChannels()

        NotificationCenter.default.publisher(for: .callVCDidHidden)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                self?.ongoingCallView.userInfo = notification.userInfo
                self?.setOngoingCallViewHidden(false)
            }
            .store(in: &cancelBags)

        NotificationCenter.default.publisher(for: .ongoingCallViewDidTap)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                self?.setOngoingCallViewHidden(true)
            }
            .store(in: &cancelBags)

        NotificationCenter.default.publisher(for: .callDidEnded)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let callId = notification.userInfo?["call_id"] as? String,
                      callId == self?.ongoingCallView.callId else {
                    return
                }
                self?.setOngoingCallViewHidden(true)
            }
            .store(in: &cancelBags)

        NotificationCenter.default.publisher(for: SessionSyncProgress.changed, object: controller.client.sessionSyncProgress)
            .merge(with: NotificationCenter.default.publisher(for: E2eeChannelReadiness.changed, object: controller.client.sessionSyncProgress))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshVisibleSyncErrorBadges()
            }
            .store(in: &cancelBags)
    }

    override open func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        skipChannelUpdates = false
        traceListView("appeared")

        if skippedRendering {
            UIView.performWithoutAnimation {
                reloadChannels()
            }
            skippedRendering = false
        }
    }

    override open func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        skipChannelUpdates = true
        traceListView("disappeared")
    }

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
    }

    open func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        // no-op
    }

    override open func contentDidChanged() {
        super.contentDidChanged()
        navigationItem.searchController?.searchBar.placeholder = L10n.ChannelList.search
    }

    override open func setUpUI() {
        super.setUpUI()
        view.embed(collectionView)

        if isChannelListStatesEnabled {
            view.embed(channelListLoadingView)
            view.embed(emptyView)
            emptyView.isHidden = true
            view.addSubview(channelListErrorView)
            channelListErrorView.pin(anchors: [.leading, .trailing, .bottom], to: view)
            channelListErrorView.hide()
        } else {
            collectionView.addSubview(loadingIndicator)
            loadingIndicator.pin(anchors: [.centerX, .centerY], to: view)
        }
    }

    override open func setUpTheme() {
        super.setUpTheme()

        collectionView.backgroundColor = theme.colors.surface
    }

    /// Replaces the channel list query and loads the new data.
    ///
    /// In case your `ChannelListController` uses a filter block, you should
    /// use the `replaceChannelListController()` function instead of this one.
    ///
    /// - Parameter query: The new channel list query.
    public func replaceQuery(_ query: ChannelListQuery) {
        let newController = controller.client.channelListController(
            query: query
        )
        replaceChannelListController(newController)
    }

    /// Replaces the channel list controller and loads the new data.
    /// - Parameter controller: The new channel list controller.
    public func replaceChannelListController(_ controller: ChannelListController) {
        self.controller = controller
        self.controller.delegate = self
        self.controller.synchronize()
        reloadChannels()
    }

    /// Build data source snapshot for collection view.
    /// By default, all channels are displaying in "all" section.
    open func buildSnapshot(from channels: [Channel]) -> NSDiffableDataSourceSnapshot<String , Channel> {
        var snapshot = NSDiffableDataSourceSnapshot<String, Channel>()
        snapshot.appendSections(["all"])
        snapshot.appendItems(channels, toSection: "all")
        return snapshot
    }

    /// Updates the list view with the most updated channels.
    open func reloadChannels(completion: (() -> Void)? = nil) {
        guard !isReloadingChannelList else {
            hasPendingReloadChannels = true
            return
        }

        isReloadingChannelList = true
        let newChannels = Array(controller.channels)
        
        var snapshot = buildSnapshot(from: newChannels)
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        
        dataSource?.apply(snapshot, animatingDifferences: true) { [weak self] in
            guard let self else {
                return
            }
            
            self.isReloadingChannelList = false
            self.traceListView("bound")

            if hasPendingReloadChannels {
                hasPendingReloadChannels = false
                reloadChannels(completion: completion)
            } else {
                completion?()
                onChannelReloaded()
            }
        }
    }

    /// Loads the next page of channels.
    open func loadMoreChannels() {
        guard !isPaginatingChannels else {
            return
        }
        isPaginatingChannels = true
        // TODO: - Enable when loadmore
        //        controller.loadNextChannels { [weak self] _ in
        //            self?.isPaginatingChannels = false
        //        }
    }

    /// Called when channel reloaded.
    open func onChannelReloaded() {
        // Implement on subclass.
    }

    @objc open func didTapOnCurrentUserAvatar(_ sender: Any) {
        router.showCurrentUserProfile()
    }

    /// Condition to show emptyView or not
    open func shouldShowEmptyView() -> Bool {
        return controller.channels.isEmpty
    }

    override open func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        collectionViewLayout.invalidateLayout()

        // Required to correctly setup navigation when view is wrapped
        // using UIHostingController and used in SwiftUI
        guard
            let parent = parent,
            parent.isUIHostingController
        else { return }
        setupParentNavigation(parent: parent)
    }

    public func setOngoingCallViewHidden(_ isHidden: Bool) {
        guard shouldShowOngoingCallView else {
            return
        }

        if ongoingCallView.superview == nil {
            self.view.addSubview(ongoingCallView)
            ongoingCallView.pin(anchors: [.top, .leading, .trailing], to: view.safeAreaLayoutGuide)
        }

        ongoingCallView.isHidden = isHidden
        collectionView.contentInset.top = isHidden ? 0 : 32
    }
    // MARK: - User info
    private func getMissingUserIds(of channels: [Channel]) -> [String] {
        var userIds: Set<String> = []
        for channel in channels {
            for member in channel.lastActiveMembers {
                let trimmedName = member.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmedName.isEmpty && trimmedName.caseInsensitiveCompare(member.userId) != .orderedSame {
                    continue
                }
                userIds.insert(member.userId)
            }
        }
        userIds = userIds.subtracting(userIdsHasFetchedInfo)
        return Array(userIds)
    }

    private func updateUserMissingInfo(of channels: [Channel]) {
        if userInfoController !== controller {
            userInfoController = controller
            userIdsHasFetchedInfo.removeAll()
            isFetchingMissingUserInfo = false
        }
        let ids = getMissingUserIds(of: channels)
        guard !ids.isEmpty, !isFetchingMissingUserInfo else { return }
        isFetchingMissingUserInfo = true
        let expectedController = controller!, expectedUser = controller.client.currentUserId
        controller.client.fetchUsers(with: ids) { [weak self] result in
            // The SDK callback follows the durable save and runs on its database queue.
            DispatchQueue.main.async {
                guard let self, self.controller === expectedController,
                      self.controller.client.currentUserId == expectedUser else { return }
                self.isFetchingMissingUserInfo = false
                switch result {
                case .success:
                    self.userIdsHasFetchedInfo.formUnion(ids)
                    self.reloadChannels()
                    // Rows from later metadata batches may have arrived during this request.
                    self.updateUserMissingInfo(of: Array(self.controller.channels))
                case .failure:
                    // Keep valid rows and do not turn a profile failure into empty/success
                    // or recursively retry the same failed request.
                    break
                }
            }
        }
    }

    // MARK: - Collection View

    /// Setup UICollectionViewDiffableDataSource
    public func setupDiffableDataSource() {
        dataSource = UICollectionViewDiffableDataSource<String, Channel>(collectionView: collectionView, cellProvider: { [weak self] collectionView, indexPath, channel in
            guard let self else {
                return nil
            }

            return self.cellItem(for: collectionView, indexPath: indexPath, channel: channel)
        })

        dataSource?.supplementaryViewProvider = { [weak self] collectionView, kind, indexPath in
            return self?.supplementaryView(for: collectionView, kind, indexPath)
        }
    }

    /// Get cell item of UICollectionView at indexPath.
    ///  - Parameters:
    ///   - collectionView: The `UICollectionView` instance.
    ///   - indexPath: The indexPath of the cell
    ///   - channel: The channel at that indexPath
    ///  - Returns: The `UICollectionViewCell` at indexPath
    open func cellItem(for collectionView: UICollectionView,
                       indexPath: IndexPath,
                       channel: Channel) -> UICollectionViewCell? {
        let cell = collectionView.dequeueReusableCell(with: components.channelListCell, for: indexPath)

        cell.itemView.content = .init(
            channel: channel,
            currentUserId: controller.client.currentUserId,
            searchResult: nil,
            hasSyncError: controller.client.hasE2eeChannelSyncError(for: channel)
        )

        cell.swipeableView.delegate = self
        cell.swipeableView.indexPath = { [weak cell, weak self] in
            guard let cell = cell else { return nil }
            return self?.collectionView.indexPath(for: cell)
        }

        return cell
    }

    private func refreshVisibleSyncErrorBadges() {
        for case let cell as ChannelListCollectionViewCell in collectionView.visibleCells {
            guard let channel = cell.itemView.content?.channel else { continue }
            cell.itemView.setSyncErrorBadgeVisible(controller.client.hasE2eeChannelSyncError(for: channel))
        }
    }

    /// Get supplimentaryView  of UICollectionView at indexPath
    ///  - Parameters:
    ///   - collectionView: The `UICollectionView` instance.
    ///   - kind: The supplementary view kind
    ///   - indexPath: The indexPath of the cell
    ///  - Returns: The `UICollectionReusableView` at indexPath
    open func supplementaryView(for collectionView: UICollectionView,
                                _ kind: String,
                                _ indexPath: IndexPath) -> UICollectionReusableView? {
        collectionView.dequeueReusableSupplementaryView(
            ofKind: ListCollectionViewLayout.separatorKind,
            withReuseIdentifier: separatorReuseIdentifier,
            for: indexPath
        )
    }
    
    open func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        channels.count
    }

    open func collectionView(
        _ collectionView: UICollectionView,
        viewForSupplementaryElementOfKind kind: String,
        at indexPath: IndexPath
    ) -> UICollectionReusableView {
        collectionView.dequeueReusableSupplementaryView(
            ofKind: ListCollectionViewLayout.separatorKind,
            withReuseIdentifier: separatorReuseIdentifier,
            for: indexPath
        )
    }

    open func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        defer {
            collectionView.deselectItem(at: indexPath, animated: true)
        }

        guard let channel = getChannel(at: indexPath) else { return }
        if channel.topicsEnabled {
            router.showTopicList(of: channel.cid)
        } else {
            router.showChannel(for: channel.cid)
        }
    }

    // MARK: - Swipeable View

    open func swipeableViewWillShowActionViews(for indexPath: IndexPath) {
        // Close other open cells
        collectionView.visibleCells.forEach {
            let cell = ($0 as? ChannelListCollectionViewCell)
            cell?.swipeableView.close()
        }

        Animate { self.collectionView.layoutIfNeeded() }
    }

    open func swipeableViewActionViews(for indexPath: IndexPath) -> [UIView] {
        let deleteView = CellActionView()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "deleteView")
        deleteView.actionButton.setImage(theme.icons.messageActionDelete, for: .normal)

        deleteView.actionButton.backgroundColor = theme.colors.error
        deleteView.actionButton.tintColor = .white

        deleteView.action = { [weak self] in self?.deleteButtonPressedForCell(at: indexPath) }

        let moreView = CellActionView()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "moreView")
        moreView.actionButton.setImage(theme.icons.more, for: .normal)

        moreView.actionButton.backgroundColor = theme.colors.surface
        moreView.actionButton.tintColor = theme.colors.text

        moreView.action = { [weak self] in self?.moreButtonPressedForCell(at: indexPath) }

        if let channel = channels[safe: indexPath.item], channel.canDeleteChannel {
            return [moreView, deleteView]
        }

        return [moreView]
    }

    /// This function is called when delete button is pressed from action items of a cell.
    /// - Parameter indexPath: IndexPath of given cell to fetch the content of it.
    open func deleteButtonPressedForCell(at indexPath: IndexPath) {
        guard let channel = getChannel(at: indexPath) else { return }
        router.didTapDeleteButton(for: channel.cid)
        closeSwipeableView(at: indexPath)
    }

    /// This function is called when more button is pressed from action items of a cell.
    /// - Parameter indexPath: IndexPath of given cell to fetch the content of it.
    open func moreButtonPressedForCell(at indexPath: IndexPath) {
        guard let channel = getChannel(at: indexPath) else { return }
        router.didTapMoreButton(for: channel.cid)
        closeSwipeableView(at: indexPath)
    }

    open func closeSwipeableView(at indexPath: IndexPath) {
        if let cell = collectionView.cellForItem(at: indexPath) as? ChannelListCollectionViewCell {
            cell.swipeableView.close()
        }
    }

    // MARK: - ChannelListControllerDelegate

    open func controllerWillChangeChannels(_ controller: ChannelListController) {
        collectionView.layoutIfNeeded()
    }

    open func controller(
        _ controller: ChannelListController,
        didChangeChannels changes: [ListChange<Channel>]
    ) {
        if skipChannelUpdates {
            skippedRendering = true
            reloadChannels()
            switch controller.state {
            case .remoteDataFetched:
                emptyView.isVisible = shouldShowEmptyView()
            default:
                break
            }
            return
        }
        
        handleStateChanges(controller.state)
    }

    // MARK: - DataControllerStateDelegate

    open func controller(_ controller: DataController, didChangeState state: DataController.State) {
        handleStateChanges(state)
    }

    /// Called whenever the channels data changes or the controller.state changes.
    /// It controls the visibility of the channel list state views.
    open func handleStateChanges(_ newState: DataController.State) {
        if isChannelListStatesEnabled {
            var shouldHideEmptyView = true
            var shouldHideErrorView = true
            var isLoading = true

            switch newState {
            case .initialized:
                shouldHideEmptyView = !shouldShowEmptyView()
                isLoading = shouldShowEmptyView()
            case .localDataFetched:
                // Unknown zero-row cache is not an authoritative empty result.
                isLoading = controller.channels.isEmpty
                reloadChannels()
                updateUserMissingInfo(of: Array(controller.channels))
                shouldHideEmptyView = true
            case .remoteDataFetched:
                isLoading = false
                shouldHideEmptyView = !shouldShowEmptyView()
                reloadChannels()
                updateUserMissingInfo(of: Array(controller.channels))
            case .localDataFetchFailed, .remoteDataFetchFailed:
                shouldHideEmptyView = !shouldShowEmptyView()
                isLoading = false
                shouldHideErrorView = isChannelListStatesEnabled ? false : true
                channelListErrorView.show()
            }
            traceListView(isLoading ? "loading" : (!shouldHideErrorView ? "error" : (shouldHideEmptyView ? "loaded" : "empty")))
            emptyView.isHidden = shouldHideEmptyView
            if isLoading, channelListLoadingView.isHidden {
                channelListLoadingView.isHidden = false
            } else if !isLoading, !channelListLoadingView.isHidden {
                channelListLoadingView.isHidden = true
            }
            if shouldHideErrorView {
                channelListErrorView.hide()
            } else {
                channelListErrorView.show()
            }
        } else {
            switch newState {
            case .initialized:
                if shouldShowEmptyView() {
                    loadingIndicator.startAnimating()
                } else {
                    loadingIndicator.stopAnimating()
                }
            case .localDataFetched:
                reloadChannels()
                updateUserMissingInfo(of: Array(controller.channels))
                loadingIndicator.stopAnimating()
            case .remoteDataFetched:
                reloadChannels()
                updateUserMissingInfo(of: Array(controller.channels))
                loadingIndicator.stopAnimating()
            default:
                loadingIndicator.stopAnimating()
            }
        }
    }

    open func getChannel(at indexPath: IndexPath) -> Channel? {
        let index = indexPath.row
        channels.assertIndexIsPresent(index)
        return channels[safe: index]
    }
}

extension Channel: Differentiable, Hashable, Equatable {
    public func isContentEqual(to source: Channel) -> Bool {
        cid == source.cid &&
        name == source.name &&
        imageURL == source.imageURL &&
        lastMessageAt == source.lastMessageAt &&
        createdAt == source.createdAt &&
        updatedAt == source.updatedAt &&
        deletedAt == source.deletedAt &&
        truncatedAt == source.truncatedAt &&
        isHidden == source.isHidden &&
        isPinned == source.isPinned &&
        isMuted == source.isMuted &&
        isBlocked == source.isBlocked &&
        createdBy == source.createdBy &&
        ownCapabilities == source.ownCapabilities &&
        memberCapabilities == source.memberCapabilities &&
        memberCount == source.memberCount &&
        membership == source.membership &&
        membership == source.membership &&
        watcherCount == source.watcherCount &&
        team == source.team &&
        reads == source.reads &&
        cooldownDuration == source.cooldownDuration &&
        previewMessage == source.previewMessage &&
        composerUnsentContent == source.composerUnsentContent &&
        topics == source.topics &&
        topicsUnreadCount == source.topicsUnreadCount
    }

    public var differenceIdentifier: Int {
        return hashValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(cid.rawValue)
    }

    static func == (lhs: Channel, rhs: Channel) -> Bool {
        return lhs.isContentEqual(to: rhs)
    }
}
