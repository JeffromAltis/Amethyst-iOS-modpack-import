#import "LauncherInstallStatus.h"
#import "HostManagerBridge.h"
#import "LauncherMenuViewController.h"
#import "LauncherPreferences.h"
#import "LauncherPreferencesViewController.h"
#import "LauncherSettingsHubViewController.h"
#import "LauncherTheme.h"
#import "UIKit+hook.h"

#import "config.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

typedef NSString *(^HubSummary)(void);

// Category entries are plain dictionaries:
//   title    localization key of the category name
//   icon     SF Symbol
//   summary  optional HubSummary block, evaluated every time the page appears
//   keys     preference keys shown on the category page, or
//   exclude  keys NOT shown (the page gets every other row, so no preference can get lost), or
//   children entries of a nested hub
static NSArray<NSString *> *HubKeysGeneral(void) { return @[@"check_sha", @"cosmetica", @"appicon"]; }
static NSArray<NSString *> *HubKeysGraphics(void) { return @[@"renderer", @"resolution", @"max_framerate", @"performance_hud", @"fullscreen_airplay",
                                                                   @"resolution_external", @"external_mode", @"external_refresh", @"external_overscan_mode", @"metalfx_upscale"]; }
static NSArray<NSString *> *HubKeysAudio(void) { return @[@"silence_other_audio", @"silence_with_switch", @"allow_microphone"]; }
static NSArray<NSString *> *HubKeysController(void) { return @[@"default_gamepad_ctrl", @"gamepad_passthrough", @"hardware_hide"]; }
static NSArray<NSString *> *HubKeysTouch(void) { return @[@"recording_hide", @"gesture_hotbar", @"disable_haptics", @"slideable_hotbar", @"press_duration", @"button_scale"]; }
static NSArray<NSString *> *HubKeysMouse(void) { return @[@"gesture_mouse", @"mouse_scale", @"mouse_speed", @"virtmouse_enable"]; }
static NSArray<NSString *> *HubKeysGyroscope(void) { return @[@"gyroscope_enable", @"gyroscope_invert_x_axis", @"gyroscope_sensitivity"]; }
static NSArray<NSString *> *HubKeysJava(void) { return @[@"manage_runtime", @"java_args", @"env_variables", @"auto_ram", @"allocated_memory"]; }

static NSArray<NSString *> *HubKeysClaimed(void) {
    NSMutableArray *all = [NSMutableArray new];
    for (NSArray *keys in @[HubKeysGeneral(), HubKeysGraphics(), HubKeysAudio(), HubKeysController(), HubKeysTouch(),
                            HubKeysMouse(), HubKeysGyroscope(), HubKeysJava()]) {
        [all addObjectsFromArray:keys];
    }
    return all;
}

static NSString *HubRendererName(void) {
    NSString *key = getPrefObject(@"video.renderer");
    NSArray *keys = getRendererKeys(YES), *names = getRendererNames(YES);
    NSUInteger index = key ? [keys indexOfObject:key] : NSNotFound;
    if (index == NSNotFound || index >= names.count) return localize(@"preference.hub.value.auto", nil);
    return names[index];
}

static NSString *HubOnOff(BOOL on) {
    return localize(on ? @"preference.hub.value.on" : @"preference.hub.value.off", nil);
}

@interface LauncherSettingsHubViewController () <UISearchBarDelegate>
@property(nonatomic) UIBarButtonItem *installPillItem;
@property(nonatomic) NSArray<NSDictionary *> *entries;
/// While searching: one row per matching setting, @{@"title", @"category", @"entry"}
@property(nonatomic) NSArray<NSDictionary *> *results;
@property(nonatomic) NSInteger selectedRow;
- (void)reloadKeepingSelection;
@end

@implementation LauncherSettingsHubViewController

+ (NSArray<NSDictionary *> *)controlEntries {
    return @[
        @{@"title": @"preference.hub.controller", @"icon": @"gamecontroller", @"keys": HubKeysController(),
          @"summary": ^NSString *{
              return [NSString stringWithFormat:@"%@ %@", localize(@"preference.title.gamepad_passthrough", nil),
                      HubOnOff(getPrefBool(@"control.gamepad_passthrough")).lowercaseString];
          }},
        @{@"title": @"preference.hub.touch", @"icon": @"hand.tap", @"keys": HubKeysTouch(),
          @"summary": ^NSString *{
              return [NSString stringWithFormat:@"%@ %ld%%", localize(@"preference.hub.button_scale", nil),
                      (long)getPrefInt(@"control.button_scale")];
          }},
        @{@"title": @"preference.hub.mouse", @"icon": @"cursorarrow", @"keys": HubKeysMouse(),
          @"summary": ^NSString *{
              return [NSString stringWithFormat:@"%@ %@", localize(@"preference.title.virtmouse_enable", nil),
                      HubOnOff(getPrefBool(@"control.virtmouse_enable")).lowercaseString];
          }},
        @{@"title": @"preference.hub.gyroscope", @"icon": @"gyroscope", @"keys": HubKeysGyroscope(),
          @"summary": ^NSString *{ return HubOnOff(getPrefBool(@"control.gyroscope_enable")); }},
    ];
}

+ (NSArray<NSDictionary *> *)topLevelEntries {
    return @[
        @{@"title": @"preference.hub.general", @"icon": @"gearshape", @"keys": HubKeysGeneral(),
          @"summary": ^NSString *{ return localize(@"preference.hub.summary.general", nil); }},
        @{@"title": @"preference.hub.graphics", @"icon": @"video", @"keys": HubKeysGraphics(),
          @"summary": ^NSString *{
              return [NSString stringWithFormat:@"%@ · %ld%%", HubRendererName(), (long)getPrefInt(@"video.resolution")];
          }},
        @{@"title": @"preference.hub.audio", @"icon": @"speaker.wave.2", @"keys": HubKeysAudio(),
          @"summary": ^NSString *{ return localize(@"preference.hub.summary.audio", nil); }},
        @{@"title": @"preference.hub.controls", @"icon": @"gamecontroller", @"children": [self controlEntries],
          @"summary": ^NSString *{ return localize(@"preference.hub.summary.controls", nil); }},
        @{@"title": @"preference.hub.java", @"icon": @"cube", @"keys": HubKeysJava(),
          @"summary": ^NSString *{
              if (getPrefBool(@"java.auto_ram")) return localize(@"preference.hub.summary.java_auto", nil);
              return [NSString stringWithFormat:@"%ld MB", (long)getPrefInt(@"java.allocated_memory")];
          }},
        @{@"title": @"preference.hub.advanced", @"icon": @"wrench.and.screwdriver", @"exclude": HubKeysClaimed(),
          @"summary": ^NSString *{ return localize(@"preference.hub.summary.advanced", nil); }},
    ];
}

- (instancetype)init {
    self = [self initWithTitle:localize(@"Settings", nil) entries:[LauncherSettingsHubViewController topLevelEntries]];
    return self;
}

- (instancetype)initWithTitle:(NSString *)title entries:(NSArray<NSDictionary *> *)entries {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = title;
    self.entries = entries;
    return self;
}

- (NSString *)imageName {
    return @"MenuSettings";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = LauncherTheme.panelBackground;
    // Search only on the top-level list (it covers every category's settings)
    if ([self.title isEqualToString:localize(@"Settings", nil)]) {
        UISearchBar *search = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 52)];
        search.searchBarStyle = UISearchBarStyleMinimal;
        search.placeholder = localize(@"settings.search", nil);
        search.delegate = self;
        self.tableView.tableHeaderView = search;
    }
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)text {
    NSString *query = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (query.length == 0) {
        self.results = nil;
        [self reloadKeepingSelection];
        return;
    }
    NSMutableArray *results = [NSMutableArray new];
    void (^scan)(NSArray<NSDictionary *> *, NSString *) = ^(NSArray<NSDictionary *> *entries, NSString *parent) {
        for (NSDictionary *entry in entries) {
            NSString *category = localize(entry[@"title"], nil);
            if (parent) category = [NSString stringWithFormat:@"%@ › %@", parent, category];
            for (NSString *key in entry[@"keys"]) {
                NSString *title = localize([@"preference.title." stringByAppendingString:key], nil);
                if ([title localizedCaseInsensitiveContainsString:query] || [category localizedCaseInsensitiveContainsString:query]) {
                    [results addObject:@{@"title": title, @"category": category, @"entry": entry}];
                }
            }
        }
    };
    for (NSDictionary *entry in self.entries) {
        if (entry[@"children"]) {
            NSArray *children = entry[@"children"];
            NSString *name = localize(entry[@"title"], nil);
            // Controls › Touch etc.
            scan(children, name);
        } else {
            scan(@[entry], nil);
        }
    }
    self.results = results;
    [self.tableView reloadData];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Only the first page of the navigation stack carries the account button, like the other launcher pages
    if (self.navigationController && self.navigationController.viewControllers.firstObject == self) {
        UIBarButtonItem *account = [sidebarViewController drawAccountButton];
        if (!self.installPillItem) self.installPillItem = [LauncherInstallPill barButtonItem];
        self.navigationItem.rightBarButtonItems = account ? @[account, self.installPillItem] : @[self.installPillItem];
    }
    // Summaries show live values: refresh them after returning from a category page
    [self reloadKeepingSelection];
}

- (void)reloadKeepingSelection {
    [self.tableView reloadData];
    if (self.onSelectPage && !self.results && self.selectedRow < (NSInteger)self.entries.count) {
        [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:self.selectedRow inSection:0]
            animated:NO scrollPosition:UITableViewScrollPositionNone];
    }
}

- (void)selectRow:(NSInteger)row {
    if (row >= (NSInteger)self.entries.count) return;
    [self loadViewIfNeeded];
    [self tableView:self.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
}

#pragma mark UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.results) return self.results.count;
    return self.entries.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    // The build information used to be the footer of the general section
    if (!self.onSelectPage && self.navigationController.viewControllers.firstObject != self) return nil;
    return [NSString stringWithFormat:@"Angel Aura Amethyst %@-%s (%s/%s)\n%@ on %@ (%s)\nPID: %d",
        NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"],
        CONFIG_TYPE, CONFIG_BRANCH, CONFIG_COMMIT,
        UIDevice.currentDevice.completeOSVersion, [HostManager GetModelName], getenv("AME_DETECTEDINST"), getpid()];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"hubCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
        cell.accessoryType = self.onSelectPage ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        if (self.onSelectPage) {
            cell.selectedBackgroundView = [UIView new];
            cell.selectedBackgroundView.backgroundColor = LauncherTheme.selectionBackground;
        }
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    }
    cell.backgroundColor = LauncherTheme.rowBackground;
    if (self.results) {
        NSDictionary *result = self.results[indexPath.row];
        cell.textLabel.text = result[@"title"];
        cell.textLabel.font = LauncherTheme.rowTitleFont;
        cell.detailTextLabel.text = result[@"category"];
        cell.detailTextLabel.font = LauncherTheme.subtitleFont;
        cell.imageView.image = [UIImage systemImageNamed:result[@"entry"][@"icon"]];
        cell.imageView.tintColor = UIColor.secondaryLabelColor;
        return cell;
    }
    NSDictionary *entry = self.entries[indexPath.row];
    cell.textLabel.text = localize(entry[@"title"], nil);
    cell.textLabel.font = LauncherTheme.rowTitleFont;
    HubSummary summary = entry[@"summary"];
    cell.detailTextLabel.text = summary ? summary() : nil;
    cell.detailTextLabel.font = LauncherTheme.subtitleFont;
    cell.imageView.image = [UIImage systemImageNamed:entry[@"icon"]];
    cell.imageView.tintColor = UIColor.secondaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.results) {
        // A search result opens the category page that holds the setting
        NSDictionary *entry = self.results[indexPath.row][@"entry"];
        UIViewController *page = [[LauncherPreferencesViewController alloc] initWithTitle:localize(entry[@"title"], nil)
            keys:entry[@"keys"] excluding:entry[@"exclude"]];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        if (self.onSelectPage) self.onSelectPage(page);
        else [self.navigationController pushViewController:page animated:YES];
        return;
    }
    if (self.onSelectPage) {
        self.selectedRow = indexPath.row;
        [self reloadKeepingSelection];
    } else {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
    }
    NSDictionary *entry = self.entries[indexPath.row];
    NSString *title = localize(entry[@"title"], nil);
    UIViewController *page;
    if (entry[@"children"]) {
        page = [[LauncherSettingsHubViewController alloc] initWithTitle:title entries:entry[@"children"]];
    } else {
        page = [[LauncherPreferencesViewController alloc] initWithTitle:title keys:entry[@"keys"] excluding:entry[@"exclude"]];
    }
    if (self.onSelectPage) {
        self.onSelectPage(page);
    } else {
        [self.navigationController pushViewController:page animated:YES];
    }
}

@end

#pragma mark - Two-pane page

@interface LauncherSettingsPageViewController () <UINavigationControllerDelegate>
@property(nonatomic) UIBarButtonItem *installPillItem;
@property(nonatomic) LauncherSettingsHubViewController *hub;
@property(nonatomic) UINavigationController *detail;
@end

@implementation LauncherSettingsPageViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = localize(@"Settings", nil);
    self.view.backgroundColor = LauncherTheme.contentBackground;

    self.hub = [LauncherSettingsHubViewController new];
    self.detail = [UINavigationController new];
    self.detail.delegate = self;
    // Its own bar shows the category name and, inside Controls, a back button
    [LauncherTheme applyBarBackground:LauncherTheme.contentBackground toNavigationController:self.detail];

    __weak typeof(self) weakSelf = self;
    self.hub.onSelectPage = ^(UIViewController *page) {
        [weakSelf.detail setViewControllers:@[page] animated:NO];
    };

    UIView *separator = [UIView new];
    separator.backgroundColor = LauncherTheme.separator;
    for (UIViewController *child in @[self.hub, self.detail]) {
        [self addChildViewController:child];
        child.view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:child.view];
        [child didMoveToParentViewController:self];
    }
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:separator];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UIView *left = self.hub.view, *right = self.detail.view;
    [NSLayoutConstraint activateConstraints:@[
        [left.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [left.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [left.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [left.widthAnchor constraintEqualToConstant:330],
        [separator.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [separator.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [separator.leadingAnchor constraintEqualToAnchor:left.trailingAnchor],
        [separator.widthAnchor constraintEqualToConstant:1],
        [right.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [right.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [right.leadingAnchor constraintEqualToAnchor:separator.trailingAnchor],
        [right.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    ]];
    [self.hub selectRow:0];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    UIBarButtonItem *account = [sidebarViewController drawAccountButton];
    if (!self.installPillItem) self.installPillItem = [LauncherInstallPill barButtonItem];
    self.navigationItem.rightBarButtonItems = account ? @[account, self.installPillItem] : @[self.installPillItem];
}

/// Summaries on the left show live values: refresh them whenever the right side changes page
- (void)navigationController:(UINavigationController *)navigationController didShowViewController:(UIViewController *)viewController animated:(BOOL)animated {
    [self.hub reloadKeepingSelection];
}

@end
