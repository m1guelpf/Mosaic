#import "WebKitSPI.h"

#import <dlfcn.h>
#import <objc/runtime.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#pragma mark - Private C & Objective-C Declarations (macOS 27.2 SDK)

extern void WKContextSetCacheModel(const void *context, uint32_t cacheModel);
extern void WKContextGarbageCollectJavaScriptObjects(const void *context);
extern bool WKPageIsPlayingVideoInPictureInPicture(const void *page);
extern bool WKPageIsPinnedToLeftSide(const void *page);
extern bool WKPageIsPinnedToRightSide(const void *page);
extern void WKPageSetRubberBandsAtLeft(const void *page, bool rubberBands);
extern void WKPageSetRubberBandsAtRight(const void *page, bool rubberBands);
extern void WKPageSetMayStartMediaWhenInWindow(const void *page, bool mayStart);
extern void WKPageTerminate(const void *page);
extern Boolean _CFHostIsDomainTopLevel(CFStringRef domain);

@interface _WKProcessPoolConfiguration : NSObject
@property (nonatomic) BOOL usesWebProcessCache;
@property (nonatomic) BOOL prewarmsProcessesAutomatically;
@property (nonatomic) BOOL processSwapsOnNavigation;
@property (nonatomic) BOOL suspendsWebProcessesAggressivelyOnMemoryPressure;
@end

@interface _WKWebsiteDataStoreConfiguration : NSObject
- (instancetype)initNonPersistentConfiguration;
- (instancetype)initWithIdentifier:(NSUUID *)identifier;
@property (nonatomic) BOOL networkCacheSpeculativeValidationEnabled;
@property (nonatomic) BOOL fastServerTrustEvaluationEnabled;
@end

@interface _WKFeature : NSObject
@property (nonatomic, copy, readonly, nullable) NSString *key;
@end

@interface NSURL (WebPrivacySPI)
- (NSURL *)_wp_urlByRemovingTrackingInformation;
@end

@interface _WKNowPlayingMetadata : NSObject
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, copy, readonly, nullable) NSString *artist;
@property (nonatomic, copy, readonly, nullable) NSString *album;
@end

@interface _WKTextExtractionConfiguration : NSObject
@property (nonatomic) NSInteger outputFormat;
@property (nonatomic) BOOL includeURLs;
@property (nonatomic) BOOL shortenURLs;
@property (nonatomic) BOOL includeRects;
@property (nonatomic) BOOL includeAccessibilityAttributes;
@property (nonatomic) BOOL includeSelectOptions;
@property (nonatomic) BOOL includeEventListeners;
@property (nonatomic) BOOL skipNearlyTransparentContent;
@property (nonatomic) BOOL includeOffscreenPasswordFields;
@property (nonatomic) BOOL includeTextInAutoFilledControls;
@property (nonatomic) NSInteger nodeIdentifierInclusion;
@property (nonatomic) NSUInteger filterOptions;
@end

@interface _WKTextExtractionResult : NSObject
@property (nonatomic, copy, readonly, nullable) NSString *textContent;
@end

@interface _WKTextExtractionInteraction : NSObject
- (instancetype)initWithAction:(NSInteger)action;
@property (nonatomic, copy, nullable) NSString *nodeIdentifier;
@property (nonatomic) CGPoint location;
@property (nonatomic, copy, nullable) NSString *text;
@property (nonatomic) BOOL replaceAll;
@property (nonatomic) BOOL scrollToVisible;
@property (nonatomic) CGSize scrollDelta;
@end

@interface _WKTextExtractionInteractionResult : NSObject
@property (nonatomic, strong, readonly, nullable) NSError *error;
@property (nonatomic, copy, readonly, nullable) NSString *summary;
@end

extern NSString * const _WKTextManipulationTokenUserInfoTagNameKey;
extern NSString * const _WKTextManipulationTokenUserInfoVisibilityKey;

@interface _WKTextManipulationExclusionRule : NSObject
- (instancetype)initExclusion:(BOOL)isExclusion forElement:(NSString *)elementName;
- (instancetype)initExclusion:(BOOL)isExclusion forAttribute:(NSString *)attributeName value:(NSString *)value;
- (instancetype)initExclusion:(BOOL)isExclusion forClass:(NSString *)className;
@end

@interface _WKTextManipulationConfiguration : NSObject
@property (nonatomic, copy, nullable) NSArray<_WKTextManipulationExclusionRule *> *exclusionRules;
@property (nonatomic) BOOL includeSubframes;
@end

@interface _WKTextManipulationToken : NSObject
@property (nonatomic, copy, nullable) NSString *identifier;
@property (nonatomic, copy, nullable) NSString *content;
@property (nonatomic, getter=isExcluded) BOOL excluded;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *userInfo;
@end

@interface _WKTextManipulationItem : NSObject
@property (nonatomic, copy, readonly, nullable) NSString *identifier;
@property (nonatomic, copy, readonly) NSArray<_WKTextManipulationToken *> *tokens;
@property (nonatomic, readonly) BOOL isSubframe;
@property (nonatomic, readonly) BOOL isCrossSiteSubframe;
- (instancetype)initWithIdentifier:(nullable NSString *)identifier
                            tokens:(NSArray<_WKTextManipulationToken *> *)tokens
                        isSubframe:(BOOL)isSubframe
               isCrossSiteSubframe:(BOOL)isCrossSiteSubframe;
@end

@interface WKProcessPool (MosaicPrivate)
+ (instancetype)_processPoolWithConfiguration:(_WKProcessPoolConfiguration *)configuration;
+ (nullable NSArray<_WKWebContentProcessInfo *> *)_webContentProcessInfo;
- (void)_warmInitialProcess;
- (void)_clearWebProcessCache;
- (void)_terminateServiceWorkers;
@end

@interface WKWebsiteDataStore (MosaicPrivate)
+ (instancetype)_storeWithConfiguration:(_WKWebsiteDataStoreConfiguration *)configuration;
@end

@interface WKWebViewConfiguration (MosaicPrivate)
- (void)_setVisitedLinkStore:(nullable _WKVisitedLinkStore *)store;
- (void)_setProcessDisplayName:(nullable NSString *)name;
- (void)_setCPULimit:(double)cpuLimit;
@end

@interface WKPreferences (MosaicPrivate)
+ (NSArray<_WKFeature *> *)_features;
- (void)_setEnabled:(BOOL)enabled forFeature:(_WKFeature *)feature;
- (void)_setHiddenPageDOMTimerThrottlingAutoIncreases:(BOOL)enabled;
- (void)_setInvisibleMediaAutoplayNotPermitted:(BOOL)notPermitted;
- (void)_setDeveloperExtrasEnabled:(BOOL)enabled;
@end

@interface WKWebView (MosaicPrivate)
@property (nonatomic, readonly) BOOL _isSuspended;
- (void)_suspendPage:(void (^)(BOOL succeeded))completionHandler;
- (void)_resumePage:(void (^)(BOOL succeeded))completionHandler;
- (BOOL)_tryClose;
- (void)_setPageMuted:(NSUInteger)mutedState;
- (NSUInteger)_mediaMutedState;
- (nullable const void *)_pageRefForTransitionToWKWebView;
- (BOOL)_hasActiveVideoForControlsManager;
- (void)_updateMediaPlaybackControlsManager;
- (BOOL)_canTogglePictureInPicture;
- (BOOL)_isPictureInPictureActive;
- (void)_togglePictureInPicture;
- (void)_setNowPlayingMetadataObserver:(void (^ _Nullable)(_WKNowPlayingMetadata * _Nullable))observer;
- (void)_setIconLoadingDelegate:(nullable id)delegate;
- (void)_extractDebugTextWithConfiguration:(_WKTextExtractionConfiguration *)configuration
                         completionHandler:(void (^)(_WKTextExtractionResult * _Nullable))completionHandler;
- (void)_performInteraction:(_WKTextExtractionInteraction *)interaction
          completionHandler:(void (^)(_WKTextExtractionInteractionResult * _Nullable))completionHandler;
- (void)_requestJSHandleForNodeIdentifier:(NSString *)nodeIdentifier
                               searchText:(nullable NSString *)searchText
                        completionHandler:(void (^)(WKJSHandle * _Nullable handle))completionHandler;
- (void)_setTextManipulationDelegate:(nullable id)delegate;
- (void)_startTextManipulationsWithConfiguration:(nullable _WKTextManipulationConfiguration *)configuration
                                      completion:(void (^)(void))completion;
- (void)_completeTextManipulationForItems:(NSArray<_WKTextManipulationItem *> *)items
                               completion:(void (^)(NSArray<NSError *> *errors))completion;
@end

#pragma mark - Process Pool, Data Store & Preferences

@implementation MosaicProcessPool {
    WKProcessPool *_pool;
}

- (instancetype)init {
    if ((self = [super init])) {
        _WKProcessPoolConfiguration *cfg = [_WKProcessPoolConfiguration new];
        cfg.usesWebProcessCache = YES;
        cfg.prewarmsProcessesAutomatically = YES;
        cfg.processSwapsOnNavigation = YES;
        cfg.suspendsWebProcessesAggressivelyOnMemoryPressure = YES;
        _pool = [WKProcessPool _processPoolWithConfiguration:cfg];
        WKContextSetCacheModel((__bridge const void *)_pool, 2); // PrimaryWebBrowser
    }
    return self;
}

+ (NSArray<_WKWebContentProcessInfo *> *)webContentProcessInfo {
    return [WKProcessPool _webContentProcessInfo] ?: @[];
}

- (id)backingPool { return _pool; }
- (void)warmInitialProcess { [_pool _warmInitialProcess]; }
- (void)clearWebProcessCache { [_pool _clearWebProcessCache]; }
- (void)terminateServiceWorkers { [_pool _terminateServiceWorkers]; }
- (void)garbageCollectJavaScriptObjects { WKContextGarbageCollectJavaScriptObjects((__bridge const void *)_pool); }

@end

WKWebsiteDataStore *MosaicCreateTunedDataStore(NSUUID * _Nullable profileID, BOOL isPrivate) {
    if (!isPrivate && !profileID) { return [WKWebsiteDataStore defaultDataStore]; }
    _WKWebsiteDataStoreConfiguration *cfg = isPrivate
        ? [[_WKWebsiteDataStoreConfiguration alloc] initNonPersistentConfiguration]
        : [[_WKWebsiteDataStoreConfiguration alloc] initWithIdentifier:profileID];
    cfg.networkCacheSpeculativeValidationEnabled = YES;
    cfg.fastServerTrustEvaluationEnabled = YES;
    return [WKWebsiteDataStore _storeWithConfiguration:cfg];
}

WKWebViewConfiguration *MosaicCreateExtensionWebViewConfiguration(WKWebsiteDataStore *dataStore) {
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    // Set the pool before WebKit copies this configuration for each extension view.
    configuration.processPool = [WKProcessPool new];
    configuration.websiteDataStore = dataStore;
    configuration.userContentController = [WKUserContentController new];
    configuration.writingToolsBehavior = NSWritingToolsBehaviorNone;
    return configuration;
}

void MosaicConfigureWebViewConfiguration(
    WKWebViewConfiguration *configuration, MosaicProcessPool *processPool, _WKVisitedLinkStore * _Nullable visitedLinkStore, NSString * _Nullable processDisplayName
) {
    configuration.processPool = processPool.backingPool;
    if (visitedLinkStore) { [configuration _setVisitedLinkStore:visitedLinkStore]; }
    if (processDisplayName) { [configuration _setProcessDisplayName:processDisplayName]; }
    [configuration _setCPULimit:0.5];
}

void MosaicConfigureSafariParityPreferences(WKPreferences *preferences) {
    static NSArray<_WKFeature *> *enabledFeatures = nil;
    static NSArray<_WKFeature *> *disabledFeatures = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary<NSString *, _WKFeature *> *index = [NSMutableDictionary dictionary];
        for (_WKFeature *feature in [WKPreferences _features]) {
            if (feature.key) { index[feature.key] = feature; }
        }
        NSArray<_WKFeature *> *(^resolve)(NSArray<NSString *> *) = ^(NSArray<NSString *> *keys) {
            NSMutableArray<_WKFeature *> *result = [NSMutableArray arrayWithCapacity:keys.count];
            for (NSString *key in keys) { if (index[key]) { [result addObject:index[key]]; } }
            return [result copy];
        };
        enabledFeatures = resolve(@[
            @"ApplePayEnabled", @"MediaDevicesEnabled", @"AllowsPictureInPictureMediaPlayback",
            @"RequestIdleCallbackEnabled", @"IsAccessibilityIsolatedTreeEnabled", @"AsynchronousSpellCheckingEnabled",
            @"ThreadedTimeBasedAnimationsEnabled", @"RespondToThermalPressureAggressively",
            @"MultiProcessBackForwardCacheEnabled",
            @"LinkPrefetchEnabled", @"WebCodecsAV1Enabled", @"WebRTCAV1CodecEnabled",
            @"FilterLinkDecorationByDefaultEnabled",
            @"VerifyWindowOpenUserGestureFromUIProcess", @"IFrameResourceMonitoringEnabled",
            @"ContextMenuQRCodeDetectionEnabled", @"ImageAnalysisDuringFindInPageEnabled", @"FindInVideoEnabled",
            @"ServiceControlsEnabled", @"ImageControlsEnabled", @"ShowMediaStatsContextMenuItemEnabled",
        ]);
        disabledFeatures = resolve(@[
            @"BackspaceKeyNavigationEnabled",
            @"SpeculationRulesPrefetchEnabled",
        ]);
    });

    preferences.elementFullscreenEnabled = YES;
    [preferences _setHiddenPageDOMTimerThrottlingAutoIncreases:YES];
    [preferences _setInvisibleMediaAutoplayNotPermitted:YES];
    [preferences _setDeveloperExtrasEnabled:YES];
    for (_WKFeature *feature in enabledFeatures) { [preferences _setEnabled:YES forFeature:feature]; }
    for (_WKFeature *feature in disabledFeatures) { [preferences _setEnabled:NO forFeature:feature]; }
}

#pragma mark - WKWebView SPI

static const void *kMosaicIconBridgeKey = &kMosaicIconBridgeKey;
static const void *kMosaicTextManipulationBridgeKey = &kMosaicTextManipulationBridgeKey;
static const NSUInteger kMosaicMutedAudioBit = 1 << 0;

static inline void MosaicDispatchMain(dispatch_block_t block) {
    if ([NSThread isMainThread]) { block(); }
    else { dispatch_async(dispatch_get_main_queue(), block); }
}

@implementation MosaicTextManipulationToken
- (instancetype)initWithIdentifier:(NSString *)identifier
                           content:(NSString *)content
                        isExcluded:(BOOL)isExcluded
                         isVisible:(BOOL)isVisible
                           tagName:(nullable NSString *)tagName
{
    if ((self = [super init])) {
        _identifier = [identifier copy] ?: @"";
        _content = [content copy] ?: @"";
        _isExcluded = isExcluded;
        _isVisible = isVisible;
        _tagName = [tagName copy];
    }
    return self;
}
@end

@implementation MosaicTextManipulationItem
- (instancetype)initWithIdentifier:(NSString *)identifier
                            tokens:(NSArray<MosaicTextManipulationToken *> *)tokens
                        isSubframe:(BOOL)isSubframe
               isCrossSiteSubframe:(BOOL)isCrossSiteSubframe
{
    if ((self = [super init])) {
        _identifier = [identifier copy] ?: @"";
        _tokens = [tokens copy] ?: @[];
        _isSubframe = isSubframe;
        _isCrossSiteSubframe = isCrossSiteSubframe;
    }
    return self;
}
@end

static MosaicTextManipulationItem * _Nullable MosaicWrapTextManipulationItem(_WKTextManipulationItem *wkItem) {
    NSString *itemID = wkItem.identifier;
    if (itemID.length == 0) { return nil; }
    NSArray<_WKTextManipulationToken *> *rawTokens = wkItem.tokens;
    NSMutableArray<MosaicTextManipulationToken *> *tokens = [NSMutableArray arrayWithCapacity:rawTokens.count];
    for (_WKTextManipulationToken *tok in rawTokens) {
        NSString *tokID = tok.identifier;
        if (tokID.length == 0) { continue; }
        NSDictionary<NSString *, id> *info = tok.userInfo;
        id visObj = info[_WKTextManipulationTokenUserInfoVisibilityKey];
        BOOL visible = [visObj respondsToSelector:@selector(boolValue)] ? [visObj boolValue] : NO;
        id tagObj = info[_WKTextManipulationTokenUserInfoTagNameKey];
        NSString *tagName = [tagObj isKindOfClass:[NSString class]] ? (NSString *)tagObj : nil;
        [tokens addObject:[[MosaicTextManipulationToken alloc] initWithIdentifier:tokID
                                                                          content:(tok.content ?: @"")
                                                                       isExcluded:tok.isExcluded
                                                                        isVisible:visible
                                                                          tagName:tagName]];
    }
    if (tokens.count == 0) { return nil; }
    return [[MosaicTextManipulationItem alloc] initWithIdentifier:itemID
                                                           tokens:tokens
                                                       isSubframe:wkItem.isSubframe
                                              isCrossSiteSubframe:wkItem.isCrossSiteSubframe];
}

@interface MosaicTextManipulationBridge : NSObject
@property (nonatomic, copy) void (^onItems)(NSArray<MosaicTextManipulationItem *> *items);
@end

@implementation MosaicTextManipulationBridge
- (void)_webView:(WKWebView *)webView didFindTextManipulationItems:(NSArray<_WKTextManipulationItem *> *)items {
    void (^callback)(NSArray<MosaicTextManipulationItem *> *) = self.onItems;
    if (!callback || items.count == 0) { return; }
    NSMutableArray<MosaicTextManipulationItem *> *wrapped = [NSMutableArray arrayWithCapacity:items.count];
    for (_WKTextManipulationItem *item in items) {
        MosaicTextManipulationItem *mapped = MosaicWrapTextManipulationItem(item);
        if (mapped) { [wrapped addObject:mapped]; }
    }
    if (wrapped.count > 0) {
        NSArray<MosaicTextManipulationItem *> *copy = [wrapped copy];
        MosaicDispatchMain(^{ callback(copy); });
    }
}

- (void)_webView:(WKWebView *)webView didFindTextManipulationItem:(_WKTextManipulationItem *)item {
    if (item) { [self _webView:webView didFindTextManipulationItems:@[item]]; }
}
@end

@interface MosaicIconLoadingBridge : NSObject
@property (nonatomic, copy) void (^handler)(NSString *host, NSData *data);
@end

@implementation MosaicIconLoadingBridge
- (void)webView:(WKWebView *)webView shouldLoadIconWithParameters:(id)parameters
    completionHandler:(void (^)(void (^ _Nullable)(NSData * _Nullable)))completionHandler
{
    NSString *host = webView.URL.host;
    void (^handler)(NSString *, NSData *) = self.handler;
    if (host.length == 0 || !handler) { completionHandler(nil); return; }
    completionHandler(^(NSData * _Nullable data) { if (data.length > 0) { handler(host, data); } });
}
@end

// Extract NSError text in Objective-C to avoid macOS 27 WKNSError Swift bridging crashes.
static NSString * _Nullable MosaicErrorMessage(NSError * _Nullable error, BOOL preferHelpAnchor) {
    if (!error) { return nil; }
    if (preferHelpAnchor) {
        NSString *help = [error.userInfo[NSHelpAnchorErrorKey] isKindOfClass:[NSString class]] ? error.userInfo[NSHelpAnchorErrorKey] : nil;
        if (help.length > 0) { return help; }
    }
    NSString *desc = [error.userInfo[NSLocalizedDescriptionKey] isKindOfClass:[NSString class]] ? error.userInfo[NSLocalizedDescriptionKey] : nil;
    return desc.length > 0 ? desc : error.localizedDescription;
}

static const void *kMosaicPageSuspendedKey = &kMosaicPageSuspendedKey;

@implementation WKWebView (MosaicSPI)

- (BOOL)mosaic_isAudioMuted { return ([self _mediaMutedState] & kMosaicMutedAudioBit) != 0; }
- (void)setMosaic_isAudioMuted:(BOOL)muted {
    NSUInteger state = [self _mediaMutedState];
    [self _setPageMuted:muted ? (state | kMosaicMutedAudioBit) : (state & ~kMosaicMutedAudioBit)];
}

- (BOOL)mosaic_isPageSuspended {
    return [objc_getAssociatedObject(self, kMosaicPageSuspendedKey) boolValue];
}

- (void)mosaic_suspendPage:(void (^)(BOOL))completionHandler {
    BOOL wasSuspended = self.mosaic_isPageSuspended;
    objc_setAssociatedObject(self, kMosaicPageSuspendedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak typeof(self) weakSelf = self;
    [self _suspendPage:^(BOOL succeeded) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && !succeeded && !wasSuspended) {
            objc_setAssociatedObject(strongSelf, kMosaicPageSuspendedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        completionHandler(succeeded);
    }];
}

- (void)mosaic_resumePage:(void (^)(BOOL))completionHandler {
    __weak typeof(self) weakSelf = self;
    [self _resumePage:^(BOOL succeeded) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && succeeded) {
            objc_setAssociatedObject(strongSelf, kMosaicPageSuspendedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        completionHandler(succeeded);
    }];
}

- (BOOL)mosaic_canTogglePictureInPicture {
    if (self._isSuspended || self.mosaic_isPageSuspended || ![self _hasActiveVideoForControlsManager]) { return NO; }
    [self _updateMediaPlaybackControlsManager];
    return [self _canTogglePictureInPicture];
}

static inline const void * _Nullable MosaicLivePageRef(WKWebView *webView) {
    return webView._isClosed ? NULL : [webView _pageRefForTransitionToWKWebView];
}

- (BOOL)mosaic_isPictureInPictureActive {
    if (!self._isSuspended && !self.mosaic_isPageSuspended && [self _hasActiveVideoForControlsManager]) {
        [self _updateMediaPlaybackControlsManager];
    }
    if ([self _isPictureInPictureActive]) { return YES; }
    const void *page = MosaicLivePageRef(self);
    return page != NULL && WKPageIsPlayingVideoInPictureInPicture(page);
}

- (void)mosaic_togglePictureInPicture {
    if (self._isSuspended || self.mosaic_isPageSuspended) { return; }
    [self _updateMediaPlaybackControlsManager];
    [self _togglePictureInPicture];
}

- (BOOL)mosaic_isPinnedToLeftSide {
    const void *page = MosaicLivePageRef(self);
    return page == NULL || WKPageIsPinnedToLeftSide(page);
}
- (BOOL)mosaic_isPinnedToRightSide {
    const void *page = MosaicLivePageRef(self);
    return page == NULL || WKPageIsPinnedToRightSide(page);
}
- (void)mosaic_setHorizontalRubberBandingAtLeft:(BOOL)left right:(BOOL)right {
    const void *page = MosaicLivePageRef(self);
    if (page) { WKPageSetRubberBandsAtLeft(page, (bool)left); WKPageSetRubberBandsAtRight(page, (bool)right); }
}

- (void)mosaic_setMayStartMediaWhenInWindow:(BOOL)mayStart {
    const void *page = MosaicLivePageRef(self);
    if (page) { WKPageSetMayStartMediaWhenInWindow(page, (bool)mayStart); }
}

- (MosaicTryCloseResult)mosaic_tryClose {
    @try {
        return [self _tryClose] ? MosaicTryCloseResultClosedImmediately : MosaicTryCloseResultPending;
    } @catch (NSException *exception) {
        return MosaicTryCloseResultSuspended;
    }
}

- (BOOL)mosaic_terminateWebProcess {
    if (self._webProcessIdentifier <= 0) { return NO; }
    const void *page = MosaicLivePageRef(self);
    if (!page) { return NO; }
    WKPageTerminate(page);
    return YES;
}

- (void)mosaic_setNowPlayingObserver:(void (^ _Nullable)(NSString * _Nullable, NSString * _Nullable, NSString * _Nullable))observer {
    if (!observer) { [self _setNowPlayingMetadataObserver:nil]; return; }
    [self _setNowPlayingMetadataObserver:^(_WKNowPlayingMetadata * _Nullable meta) {
        if (!meta) { observer(nil, nil, nil); return; }
        observer([meta.title copy], [meta.artist copy], [meta.album copy]);
    }];
}

- (void)mosaic_setIconDataHandler:(void (^ _Nullable)(NSString *, NSData *))handler {
    if (!handler) {
        [self _setIconLoadingDelegate:nil];
        objc_setAssociatedObject(self, kMosaicIconBridgeKey, nil, OBJC_ASSOCIATION_ASSIGN);
        return;
    }
    MosaicIconLoadingBridge *bridge = [MosaicIconLoadingBridge new];
    bridge.handler = handler;
    objc_setAssociatedObject(self, kMosaicIconBridgeKey, bridge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self _setIconLoadingDelegate:bridge];
}

- (void)mosaic_extractTextIncludingStructure:(BOOL)includeStructure useFilters:(BOOL)useFilters completionHandler:(void (^)(NSString * _Nullable))completion {
    if (self._isClosed || self.mosaic_isPageSuspended) { completion(nil); return; }
    _WKTextExtractionConfiguration *cfg = [_WKTextExtractionConfiguration new];
    cfg.outputFormat = includeStructure ? 0 : 2;
    cfg.includeURLs = YES;
    cfg.shortenURLs = includeStructure;
    cfg.includeRects = NO;
    cfg.includeAccessibilityAttributes = includeStructure;
    cfg.includeSelectOptions = includeStructure;
    cfg.includeEventListeners = includeStructure;
    cfg.skipNearlyTransparentContent = YES;
    cfg.includeOffscreenPasswordFields = NO;
    cfg.includeTextInAutoFilledControls = NO;
    cfg.nodeIdentifierInclusion = includeStructure ? 2 : 0;
    if (!useFilters && [cfg respondsToSelector:@selector(setFilterOptions:)]) {
        cfg.filterOptions = 0;
    }
    [self _extractDebugTextWithConfiguration:cfg completionHandler:^(_WKTextExtractionResult * _Nullable result) {
        if (!result) { completion(nil); return; }
        completion([(result.textContent ?: @"") copy]);
    }];
}

- (void)mosaic_performInteraction:(MosaicTextExtractionAction)action nodeIdentifier:(nullable NSString *)nodeIdentifier
                         location:(nullable NSValue *)locationPointValue text:(nullable NSString *)text replaceAll:(BOOL)replaceAll
                      scrollDelta:(CGSize)scrollDelta completionHandler:(void (^)(NSString * _Nullable, NSString * _Nullable))completion
{
    if (self._isClosed || self.mosaic_isPageSuspended) { completion(@"Page is unavailable.", nil); return; }
    _WKTextExtractionInteraction *interaction = [[_WKTextExtractionInteraction alloc] initWithAction:(NSInteger)action];
    if (nodeIdentifier) { interaction.nodeIdentifier = nodeIdentifier; }
    if (locationPointValue) { interaction.location = locationPointValue.pointValue; }
    if (text) { interaction.text = text; }
    interaction.replaceAll = replaceAll;
    interaction.scrollToVisible = YES;
    if (scrollDelta.width != 0 || scrollDelta.height != 0) { interaction.scrollDelta = scrollDelta; }
    [self _performInteraction:interaction completionHandler:^(_WKTextExtractionInteractionResult * _Nullable result) {
        if (!result) { completion(@"Native interaction unavailable.", nil); return; }
        completion([MosaicErrorMessage(result.error, NO) copy], [result.summary copy]);
    }];
}

- (void)mosaic_callAsyncJavaScript:(NSString *)functionBody nodeIdentifier:(NSString *)nodeIdentifier
                         arguments:(nullable NSDictionary<NSString *, id> *)arguments
                 completionHandler:(void (^)(id _Nullable, NSString * _Nullable))completion
{
    if (self._isClosed || self.mosaic_isPageSuspended) { completion(nil, @"Page is unavailable."); return; }
    [self _requestJSHandleForNodeIdentifier:nodeIdentifier searchText:nil completionHandler:^(WKJSHandle * _Nullable handle) {
        if (!handle || self._isClosed || self.mosaic_isPageSuspended) {
            MosaicDispatchMain(^{ completion(nil, handle ? @"Page is unavailable." : [NSString stringWithFormat:@"Element not found for nodeID %@", nodeIdentifier]); });
            return;
        }
        NSMutableDictionary<NSString *, id> *merged = arguments ? [arguments mutableCopy] : [NSMutableDictionary dictionaryWithCapacity:1];
        merged[@"el"] = handle;
        WKContentWorld *world = handle.contentWorld ?: [WKContentWorld pageWorld];
        [self callAsyncJavaScript:functionBody arguments:merged inFrame:handle.sourceFrame inContentWorld:world
                completionHandler:^(id _Nullable result, NSError * _Nullable error) {
            NSString *message = [MosaicErrorMessage(error, NO) copy];
            MosaicDispatchMain(^{ completion(result, message); });
        }];
    }];
}

- (void)mosaic_startTextManipulationIncludingSubframes:(BOOL)includeSubframes
                                               onItems:(void (^)(NSArray<MosaicTextManipulationItem *> *))onItems
                                     completionHandler:(void (^)(void))completion
{
    if (self._isClosed || self.mosaic_isPageSuspended) { completion(); return; }
    MosaicTextManipulationBridge *bridge = [MosaicTextManipulationBridge new];
    bridge.onItems = onItems;
    objc_setAssociatedObject(self, kMosaicTextManipulationBridgeKey, bridge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self _setTextManipulationDelegate:bridge];

    _WKTextManipulationConfiguration *cfg = [_WKTextManipulationConfiguration new];
    cfg.includeSubframes = includeSubframes;
    cfg.exclusionRules = @[
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forElement:@"code"],
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forElement:@"pre"],
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forElement:@"kbd"],
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forElement:@"samp"],
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forElement:@"var"],
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forClass:@"notranslate"],
        [[_WKTextManipulationExclusionRule alloc] initExclusion:YES forAttribute:@"translate" value:@"no"],
    ];
    [self _startTextManipulationsWithConfiguration:cfg completion:^{
        MosaicDispatchMain(completion);
    }];
}

- (void)mosaic_stopTextManipulation {
    [self _setTextManipulationDelegate:nil];
    objc_setAssociatedObject(self, kMosaicTextManipulationBridgeKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

- (void)mosaic_completeTextManipulationForItems:(NSArray<MosaicTextManipulationItem *> *)items
                              completionHandler:(void (^)(NSArray<NSString *> *))completion
{
    if (items.count == 0 || self._isClosed || self.mosaic_isPageSuspended) { completion(@[]); return; }
    NSMutableArray<_WKTextManipulationItem *> *wkItems = [NSMutableArray arrayWithCapacity:items.count];
    for (MosaicTextManipulationItem *item in items) {
        NSMutableArray<_WKTextManipulationToken *> *wkTokens = [NSMutableArray arrayWithCapacity:item.tokens.count];
        for (MosaicTextManipulationToken *tok in item.tokens) {
            _WKTextManipulationToken *wkTok = [_WKTextManipulationToken new];
            wkTok.identifier = tok.identifier;
            wkTok.content = tok.content;
            wkTok.excluded = tok.isExcluded;
            [wkTokens addObject:wkTok];
        }
        [wkItems addObject:[[_WKTextManipulationItem alloc] initWithIdentifier:item.identifier
                                                                        tokens:wkTokens
                                                                    isSubframe:item.isSubframe
                                                           isCrossSiteSubframe:item.isCrossSiteSubframe]];
    }
    [self _completeTextManipulationForItems:wkItems completion:^(NSArray<NSError *> *errors) {
        NSMutableArray<NSString *> *messages = [NSMutableArray arrayWithCapacity:errors.count];
        for (NSError *err in errors) {
            NSString *msg = MosaicErrorMessage(err, NO);
            if (msg.length > 0) { [messages addObject:msg]; }
        }
        NSArray<NSString *> *copy = [messages copy];
        MosaicDispatchMain(^{ completion(copy); });
    }];
}

@end

@implementation WKContentRuleListStore (MosaicSPI)

- (void)mosaic_compileContentRuleListForIdentifier:(NSString *)identifier encodedContentRuleList:(NSString *)encodedContentRuleList
                                 completionHandler:(void (^)(WKContentRuleList * _Nullable, NSString * _Nullable))completion
{
    [self compileContentRuleListForIdentifier:identifier encodedContentRuleList:encodedContentRuleList
                            completionHandler:^(WKContentRuleList * _Nullable list, NSError * _Nullable error) {
        NSString *message = (!list || error) ? (MosaicErrorMessage(error, YES) ?: @"Unknown compilation error.") : nil;
        MosaicDispatchMain(^{ completion(list, message); });
    }];
}

@end

@implementation MosaicNavigationErrorInfo {
    id _peerTrust;
}

- (instancetype)initWithError:(NSError *)error {
    if ((self = [super init])) {
        _domain = [error.domain copy] ?: @"";
        _code = error.code;
        NSDictionary *info = error.userInfo;
        id urlObj = info[NSURLErrorFailingURLErrorKey];
        if ([urlObj isKindOfClass:[NSURL class]]) {
            _failingURL = [(NSURL *)urlObj copy];
        } else if ([info[NSURLErrorFailingURLStringErrorKey] isKindOfClass:[NSString class]]) {
            _failingURL = [NSURL URLWithString:info[NSURLErrorFailingURLStringErrorKey]];
        }
        id trustObj = info[NSURLErrorFailingURLPeerTrustErrorKey];
        if (trustObj && CFGetTypeID((__bridge CFTypeRef)trustObj) == SecTrustGetTypeID()) {
            _peerTrust = trustObj;
        }
        NSError *underlying = [info[NSUnderlyingErrorKey] isKindOfClass:[NSError class]] ? info[NSUnderlyingErrorKey] : nil;
        for (NSDictionary *dict in underlying ? @[info, underlying.userInfo] : @[info]) {
            NSNumber *domainNum = [dict[@"_kCFStreamErrorDomainKey"] isKindOfClass:[NSNumber class]] ? dict[@"_kCFStreamErrorDomainKey"] : nil;
            NSNumber *codeNum = [dict[@"_kCFStreamErrorCodeKey"] isKindOfClass:[NSNumber class]] ? dict[@"_kCFStreamErrorCodeKey"] : nil;
            if (domainNum || codeNum) {
                _streamErrorDomain = domainNum.integerValue;
                _streamErrorCode = codeNum.integerValue;
                break;
            }
        }
    }
    return self;
}

- (nullable SecTrustRef)copyPeerTrust {
    return _peerTrust ? (SecTrustRef)CFRetain((__bridge CFTypeRef)_peerTrust) : NULL;
}

@end

NSArray<NSString *> *MosaicExtensionContextErrorMessages(WKWebExtensionContext *context) {
    NSMutableArray<NSString *> *messages = [NSMutableArray array];
    for (NSError *error in context.errors) {
        NSString *desc = MosaicErrorMessage(error, NO);
        if (desc.length > 0) { [messages addObject:desc]; }
    }
    return [messages copy];
}

static const void *kMosaicExtensionMenuContextIDKey = &kMosaicExtensionMenuContextIDKey;
static NSString *gActiveExtensionMenuContextID = nil;

static Class MosaicWebExtensionMenuItemClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"_WKWebExtensionMenuItem"); });
    return cls;
}

typedef id __attribute__((ns_returns_retained)) (*MosaicExtMenuItemInitIMP)(
    id __attribute__((ns_consumed)), SEL, NSString *, id
);
static MosaicExtMenuItemInitIMP gOrigExtMenuItemInitIMP = NULL;

static id __attribute__((ns_returns_retained)) MosaicTrackedExtMenuItemInit(
    id __attribute__((ns_consumed)) selfObj, SEL _cmd, NSString *title, id handler
) {
    id result = gOrigExtMenuItemInitIMP(selfObj, _cmd, title, handler);
    if (result && gActiveExtensionMenuContextID.length > 0) {
        objc_setAssociatedObject(result, kMosaicExtensionMenuContextIDKey, gActiveExtensionMenuContextID, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return result;
}

void MosaicTrackWebExtensionMenuContext(NSString * _Nullable contextID) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = MosaicWebExtensionMenuItemClass();
        Method method = cls ? class_getInstanceMethod(cls, NSSelectorFromString(@"initWithTitle:handler:")) : NULL;
        if (!method) { return; }
        gOrigExtMenuItemInitIMP = (MosaicExtMenuItemInitIMP)method_getImplementation(method);
        method_setImplementation(method, (IMP)MosaicTrackedExtMenuItemInit);
    });
    gActiveExtensionMenuContextID = [contextID copy];
}

@implementation NSMenuItem (MosaicSPI)
- (BOOL)mosaic_isWebExtensionItem {
    Class cls = MosaicWebExtensionMenuItemClass();
    return cls != Nil && [self isKindOfClass:cls];
}
- (nullable NSString *)mosaic_webExtensionContextID {
    return objc_getAssociatedObject(self, kMosaicExtensionMenuContextIDKey);
}
@end

BOOL MosaicIsDomainPublicSuffix(NSString *domain) {
    return domain.length > 0 && _CFHostIsDomainTopLevel((__bridge CFStringRef)domain) != 0;
}

NSURL *MosaicSanitizeTrackingURL(NSURL *url) {
    static BOOL supported = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/WebPrivacy.framework/WebPrivacy", RTLD_LAZY);
        supported = [NSURL instancesRespondToSelector:@selector(_wp_urlByRemovingTrackingInformation)]
            && [NSURL instancesRespondToSelector:NSSelectorFromString(@"_lp_highLevelDomain")];
    });
    return supported ? ([url _wp_urlByRemovingTrackingInformation] ?: url) : url;
}

#pragma clang diagnostic pop
