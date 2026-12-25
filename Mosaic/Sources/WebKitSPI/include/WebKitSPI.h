#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MosaicTextExtractionAction) {
    MosaicTextExtractionActionClick = 0,
    MosaicTextExtractionActionTextInput = 3,
    MosaicTextExtractionActionScroll = 6,
    MosaicTextExtractionActionHover = 7,
};

typedef NS_ENUM(NSInteger, MosaicTryCloseResult) {
    MosaicTryCloseResultClosedImmediately = 0,
    MosaicTryCloseResultPending = 1,
    MosaicTryCloseResultSuspended = 2,
};

typedef NS_ENUM(NSInteger, MosaicProcessTerminationReason) {
    MosaicProcessTerminationReasonExceededMemoryLimit = 0,
    MosaicProcessTerminationReasonExceededCPULimit = 1,
    MosaicProcessTerminationReasonRequestedByClient = 2,
    MosaicProcessTerminationReasonCrash = 3,
    MosaicProcessTerminationReasonExceededSharedProcessCrashLimit = 4,
};

typedef NS_ENUM(NSInteger, MosaicDisplayCaptureDecision) {
    MosaicDisplayCaptureDecisionDeny = 0,
    MosaicDisplayCaptureDecisionScreen = 1,
    MosaicDisplayCaptureDecisionWindow = 2,
};

#pragma mark - Private WebKit Classes (macOS 27.2 SDK)

WK_SWIFT_UI_ACTOR
@interface _WKWebContentProcessInfo : NSObject
@property (nonatomic, readonly) pid_t pid;
@property (nonatomic, readonly) BOOL runningServiceWorkers;
@property (nonatomic, readonly, nullable) NSArray<WKWebView *> *webViews;
@end

WK_SWIFT_UI_ACTOR
@interface _WKVisitedLinkStore : NSObject
@end

WK_SWIFT_UI_ACTOR
@interface _WKInspector : NSObject
@property (nonatomic, readonly, getter=isVisible) BOOL visible;
@property (nonatomic, readonly, getter=isElementSelectionActive) BOOL elementSelectionActive;
@property (nonatomic, readonly, nullable) WKWebView *inspectorWebView;
- (void)show;
- (void)showConsole;
- (void)showResources;
- (void)toggleElementSelection;
- (void)close;
@end

WK_SWIFT_UI_ACTOR
@interface _WKHitTestResult : NSObject
@property (nonatomic, copy, readonly, nullable) NSURL *absoluteLinkURL;
@property (nonatomic, copy, readonly, nullable) NSURL *absoluteImageURL;
@property (nonatomic, copy, readonly, nullable) NSURL *absoluteMediaURL;
@property (nonatomic, readonly, getter=isContentEditable) BOOL contentEditable;
@property (nonatomic, readonly, nullable) WKFrameInfo *frameInfo;
@end

WK_SWIFT_UI_ACTOR
@interface _WKContextMenuElementInfo : NSObject
@property (nonatomic, copy, readonly, nullable) _WKHitTestResult *hitTestResult;
@end

@interface _WKWebExtensionDeclarativeNetRequestTranslator : NSObject
+ (nullable NSArray<NSDictionary<NSString *, id> *> *)translateRules:(NSDictionary<NSString *, NSArray<NSDictionary<NSString *, id> *> *> *)rules
                                                        errorStrings:(NSArray<NSString *> * _Nullable * _Nullable)errorStrings;
@end

WK_SWIFT_UI_ACTOR
@interface _WKWebExtensionSidebar : NSObject
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, strong, readonly, nullable) NSViewController *viewController;
@property (nonatomic, strong, readonly, nullable) WKWebView *webView;
- (nullable NSImage *)iconForSize:(CGSize)size NS_SWIFT_NAME(icon(for:));
- (void)willOpenSidebar;
- (void)willCloseSidebar;
@end

WK_SWIFT_UI_ACTOR
@interface WKWebExtensionContext (MosaicSPI)
- (nullable _WKWebExtensionSidebar *)sidebarForTab:(nullable id<WKWebExtensionTab>)tab NS_SWIFT_NAME(sidebar(for:));
@end

WK_SWIFT_UI_ACTOR
@interface WKWebsiteDataStore (MosaicSPI)
- (void)_logUserInteraction:(NSURL *)domain completionHandler:(void (^)(void))completionHandler
    NS_SWIFT_NAME(logUserInteraction(for:completionHandler:));
@end

#pragma mark - Process Pool, Data Store & Preferences

WK_SWIFT_UI_ACTOR
@interface MosaicProcessPool : NSObject
@property (nonatomic, strong, readonly) id backingPool;
+ (NSArray<_WKWebContentProcessInfo *> *)webContentProcessInfo;
- (instancetype)init;
- (void)warmInitialProcess;
- (void)clearWebProcessCache;
- (void)terminateServiceWorkers;
- (void)garbageCollectJavaScriptObjects;
@end

WK_SWIFT_UI_ACTOR extern WKWebsiteDataStore *MosaicCreateTunedDataStore(NSUUID * _Nullable profileID, BOOL isPrivate);
WK_SWIFT_UI_ACTOR extern WKWebViewConfiguration *MosaicCreateExtensionWebViewConfiguration(WKWebsiteDataStore *dataStore);
WK_SWIFT_UI_ACTOR extern void MosaicConfigureWebViewConfiguration(
    WKWebViewConfiguration *configuration, MosaicProcessPool *processPool, _WKVisitedLinkStore * _Nullable visitedLinkStore, NSString * _Nullable processDisplayName);
WK_SWIFT_UI_ACTOR extern void MosaicConfigureSafariParityPreferences(WKPreferences *preferences);

#pragma mark - Text Manipulation SPI

NS_SWIFT_SENDABLE
@interface MosaicTextManipulationToken : NSObject
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy, readonly) NSString *content;
@property (nonatomic, readonly) BOOL isExcluded;
@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, copy, readonly, nullable) NSString *tagName;
- (instancetype)initWithIdentifier:(NSString *)identifier
                           content:(NSString *)content
                        isExcluded:(BOOL)isExcluded
                         isVisible:(BOOL)isVisible
                           tagName:(nullable NSString *)tagName;
@end

NS_SWIFT_SENDABLE
@interface MosaicTextManipulationItem : NSObject
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy, readonly) NSArray<MosaicTextManipulationToken *> *tokens;
@property (nonatomic, readonly) BOOL isSubframe;
@property (nonatomic, readonly) BOOL isCrossSiteSubframe;
- (instancetype)initWithIdentifier:(NSString *)identifier
                            tokens:(NSArray<MosaicTextManipulationToken *> *)tokens
                        isSubframe:(BOOL)isSubframe
               isCrossSiteSubframe:(BOOL)isCrossSiteSubframe;
@end

#pragma mark - WKWebView SPI

WK_SWIFT_UI_ACTOR
@interface WKWebView (MosaicDirectSPI)
@property (nonatomic, readonly) BOOL _isClosed NS_SWIFT_NAME(isClosedPage);
@property (nonatomic, readonly) BOOL _isPlayingAudio NS_SWIFT_NAME(isAudioPlaying);
@property (nonatomic, readonly) WKMediaCaptureState _displayCaptureState NS_SWIFT_NAME(displayCaptureState);
@property (nonatomic, readonly) pid_t _webProcessIdentifier NS_SWIFT_NAME(webProcessPID);
@property (nonatomic, readonly, nullable) NSView *_fullScreenPlaceholderView NS_SWIFT_NAME(fullScreenPlaceholderView);
@property (nonatomic, readonly, nullable) _WKInspector *_inspector NS_SWIFT_NAME(webInspector);

- (void)_close NS_SWIFT_NAME(closeImmediately());
- (void)_hideFindUI NS_SWIFT_NAME(hideFindUI());
- (void)_pauseNowPlayingMediaSession:(void (^)(BOOL ok))completionHandler NS_SWIFT_NAME(pauseNowPlaying(completionHandler:));
- (void)_playPredominantOrNowPlayingMediaSession:(void (^)(BOOL ok))completionHandler NS_SWIFT_NAME(playNowPlaying(completionHandler:));
- (void)_setWindowOcclusionDetectionEnabled:(BOOL)enabled NS_SWIFT_NAME(setWindowOcclusionDetectionEnabled(_:));
- (void)_doAfterNextPresentationUpdate:(WK_SWIFT_UI_ACTOR void (^)(void))updateBlock NS_SWIFT_NAME(doAfterNextPresentationUpdate(_:));
- (void)_doAfterProcessingAllPendingKeyEvents:(WK_SWIFT_UI_ACTOR void (^)(void))completionHandler NS_SWIFT_NAME(waitForPendingKeyEvents(completionHandler:));
- (void)_doAfterProcessingAllPendingMouseEvents:(WK_SWIFT_UI_ACTOR void (^)(void))completionHandler NS_SWIFT_NAME(waitForPendingMouseEvents(completionHandler:));
- (void)_preconnectToServer:(NSURL *)url NS_SWIFT_NAME(preconnect(to:));
@end

WK_SWIFT_UI_ACTOR
@interface WKWebView (MosaicSPI)
@property (nonatomic) BOOL mosaic_isAudioMuted NS_SWIFT_NAME(isAudioMuted);
@property (nonatomic, readonly) BOOL mosaic_isPageSuspended NS_SWIFT_NAME(isSuspendedPage);
@property (nonatomic, readonly) BOOL mosaic_canTogglePictureInPicture NS_SWIFT_NAME(canTogglePictureInPicture);
@property (nonatomic, readonly) BOOL mosaic_isPictureInPictureActive NS_SWIFT_NAME(isPictureInPictureActive);
@property (nonatomic, readonly) BOOL mosaic_isPinnedToLeftSide NS_SWIFT_NAME(isPinnedToLeftSide);
@property (nonatomic, readonly) BOOL mosaic_isPinnedToRightSide NS_SWIFT_NAME(isPinnedToRightSide);

- (void)mosaic_setHorizontalRubberBandingAtLeft:(BOOL)left right:(BOOL)right
    NS_SWIFT_NAME(setHorizontalRubberBanding(left:right:));

- (void)mosaic_suspendPage:(void (^)(BOOL succeeded))completionHandler NS_SWIFT_NAME(suspendPage(completionHandler:));
- (void)mosaic_resumePage:(void (^)(BOOL succeeded))completionHandler NS_SWIFT_NAME(resumePage(completionHandler:));

- (void)mosaic_setMayStartMediaWhenInWindow:(BOOL)mayStart NS_SWIFT_NAME(setMayStartMediaWhenInWindow(_:));
- (MosaicTryCloseResult)mosaic_tryClose NS_SWIFT_NAME(tryClosePage());
- (BOOL)mosaic_terminateWebProcess NS_SWIFT_NAME(terminateWebProcess());
- (void)mosaic_togglePictureInPicture NS_SWIFT_NAME(togglePictureInPicture());
- (void)mosaic_setNowPlayingObserver:(void (^ _Nullable)(NSString * _Nullable title, NSString * _Nullable artist, NSString * _Nullable album))observer NS_SWIFT_NAME(setNowPlayingObserver(_:));
- (void)mosaic_setIconDataHandler:(void (^ _Nullable)(NSString *host, NSData *data))handler NS_SWIFT_NAME(setIconDataHandler(_:));
- (void)mosaic_extractTextIncludingStructure:(BOOL)includeStructure useFilters:(BOOL)useFilters completionHandler:(void (^)(NSString * _Nullable textContent))completion
    NS_SWIFT_NAME(extractText(includeStructure:useFilters:completionHandler:));
- (void)mosaic_performInteraction:(MosaicTextExtractionAction)action nodeIdentifier:(nullable NSString *)nodeIdentifier location:(nullable NSValue *)locationPointValue
                             text:(nullable NSString *)text replaceAll:(BOOL)replaceAll scrollDelta:(CGSize)scrollDelta
                completionHandler:(void (^)(NSString * _Nullable errorMessage, NSString * _Nullable summary))completion
    NS_SWIFT_NAME(performInteraction(_:nodeIdentifier:location:text:replaceAll:scrollDelta:completionHandler:));
- (void)mosaic_callAsyncJavaScript:(NSString *)functionBody nodeIdentifier:(NSString *)nodeIdentifier
                         arguments:(nullable NSDictionary<NSString *, id> *)arguments
                 completionHandler:(WK_SWIFT_UI_ACTOR void (^)(id _Nullable result, NSString * _Nullable errorMessage))completion
    NS_SWIFT_NAME(callAsyncJavaScript(_:nodeIdentifier:arguments:completionHandler:));
- (void)mosaic_startTextManipulationIncludingSubframes:(BOOL)includeSubframes
                                               onItems:(WK_SWIFT_UI_ACTOR void (^)(NSArray<MosaicTextManipulationItem *> *items))onItems
                                     completionHandler:(WK_SWIFT_UI_ACTOR void (^)(void))completion
    NS_SWIFT_NAME(startTextManipulation(includeSubframes:onItems:completionHandler:));
- (void)mosaic_stopTextManipulation NS_SWIFT_NAME(stopTextManipulation());
- (void)mosaic_completeTextManipulationForItems:(NSArray<MosaicTextManipulationItem *> *)items
                              completionHandler:(WK_SWIFT_UI_ACTOR void (^)(NSArray<NSString *> *errorMessages))completion
    NS_SWIFT_NAME(completeTextManipulation(items:completionHandler:));
@end

WK_SWIFT_UI_ACTOR
@interface WKContentRuleListStore (MosaicSPI)
- (void)mosaic_compileContentRuleListForIdentifier:(NSString *)identifier encodedContentRuleList:(NSString *)encodedContentRuleList
                                 completionHandler:(void (^)(WKContentRuleList * _Nullable ruleList, NSString * _Nullable errorMessage))completion
    NS_SWIFT_NAME(compileContentRuleList(identifier:encoded:completionHandler:));
@end

WK_SWIFT_UI_ACTOR
@interface NSMenuItem (MosaicSPI)
@property (nonatomic, readonly) BOOL mosaic_isWebExtensionItem NS_SWIFT_NAME(isWebExtensionItem);
@property (nonatomic, copy, readonly, nullable) NSString *mosaic_webExtensionContextID NS_SWIFT_NAME(webExtensionContextID);
@end

@interface MosaicNavigationErrorInfo : NSObject
@property (nonatomic, copy, readonly) NSString *domain;
@property (nonatomic, readonly) NSInteger code;
@property (nonatomic, copy, readonly, nullable) NSURL *failingURL;
@property (nonatomic, readonly) NSInteger streamErrorDomain;
@property (nonatomic, readonly) NSInteger streamErrorCode;
- (instancetype)initWithError:(NSError *)error;
- (nullable SecTrustRef)copyPeerTrust CF_RETURNS_RETAINED;
@end

WK_SWIFT_UI_ACTOR extern NSArray<NSString *> *MosaicExtensionContextErrorMessages(WKWebExtensionContext *context);
WK_SWIFT_UI_ACTOR extern void MosaicTrackWebExtensionMenuContext(NSString * _Nullable contextID);
extern BOOL MosaicIsDomainPublicSuffix(NSString *domain);
extern NSURL *MosaicSanitizeTrackingURL(NSURL *url);

NS_ASSUME_NONNULL_END
