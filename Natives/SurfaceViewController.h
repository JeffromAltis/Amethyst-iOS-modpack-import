#import <UIKit/UIKit.h>
#import "UIKit+hook.h"

#import "customcontrols/ControlLayout.h"
#import "GameSurfaceView.h"
#import "PLLogOutputView.h"

BOOL canAppendToLog;
dispatch_group_t fatalExitGroup;

CGRect virtualMouseFrame;
CGPoint lastVirtualMousePoint;

@interface SurfaceViewController : UIViewController

@property(nonatomic) ControlLayout *ctrlView;
@property(nonatomic) GameSurfaceView* surfaceView;
@property(nonatomic) UIView *touchView;
@property UIImageView* mousePointerView;
@property(nonatomic) UIPanGestureRecognizer* scrollPanGesture;

@property(nonatomic) UIView* rootView;

- (instancetype)initWithMetadata:(NSDictionary *)metadata;
- (void)sendTouchPoint:(CGPoint)location withEvent:(int)event;
- (void)updateSavedResolution;
- (BOOL)isOnExternalDisplay;
- (UIScreen *)gameScreen;
- (void)updateGrabState;

+ (GameSurfaceView *)surface;
+ (BOOL)isRunning;

// LogView category
@property(nonatomic) PLLogOutputView* logOutputView;

// Navigation category
@property(nonatomic) NSArray *menuArray;
@property(nonatomic) UITableView *menuView;
@property(nonatomic) UIScreenEdgePanGestureRecognizer* edgeGesture;

@end

@interface SurfaceViewController(ExternalDisplay)

- (void)switchToExternalDisplay;
- (void)switchToInternalDisplay;
// Applies the chosen output mode (video.external_mode) and overscan (video.external_overscan_mode) to the external screen
- (void)applyExternalDisplaySettings;
- (void)updateDisplayPlacement;
- (void)updateExternalCursor;
- (void)updateExternalCursorSize;

@end

// The connected external display's screen, or nil
UIScreen *AMExternalScreen(void);
// Refresh rates for the external screen's current size, as @[keys, titles]; keys are "auto" and the rate in Hz
NSArray<NSArray<NSString *> *> *AMExternalRefreshChoices(void);
NSString *AMExternalRefreshTitle(NSString *key);
void AMRestoreExternalRefreshRate(void);
NSInteger AMScreenRefreshRate(UIScreen *screen);
// Output modes of the external screen as @[keys, titles]; keys are "auto" and "<width>x<height>" in pixels
NSArray<NSArray<NSString *> *> *AMExternalDisplayModeChoices(void);
NSString *AMExternalDisplayModeTitle(NSString *key);

@interface SurfaceViewController(LogView)
@end

@interface SurfaceViewController(Navigation)<UIGestureRecognizerDelegate, UITableViewDataSource, UITableViewDelegate>

- (void)actionOpenNavigationMenu;
- (void)didSelectMenuItem:(int)item;
- (void)viewWillTransitionToSize_Navigation:(CGRect)frame;

@end
