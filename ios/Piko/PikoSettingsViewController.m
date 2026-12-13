#import "PikoSettingsViewController.h"
#import "PikoBridge.h"
#import "PikoUpdates.h"
#import "PikoHiddenLog.h"
#import "PikoLoginToken.h"
#import "PikoBackup.h"
#import "PikoCountryPickerViewController.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Photos/Photos.h>
#import <objc/message.h>
#import "PikoSettings.gen.h"
#import "PikoNFB.h"
#import "PikoMenu.h"
#import "PikoFeatureFlags.h"
#import "PikoVoicePost.h"
#import <objc/runtime.h>

@interface PikoSettingsViewController () <UIDocumentPickerDelegate, UISearchResultsUpdating>
@end

/// A choice's label: a Piko string; "x:<bundle>/<KEY>" (or "x:<Name>.framework/<bundle>/<KEY>"),
/// X for iOS's own text for the same thing; "panel:<id>", X for iOS's name of a side menu entry;
/// or "=Text" where X for iOS has none.
static NSString *PikoOptionLabel(NSString *label) {
    if ([label hasPrefix:@"="]) return [label substringFromIndex:1];
    if ([label hasPrefix:@"panel:"]) {
        // X for iOS's own name for a side menu panel (T1PanelIdentity), in the app's language.
        Class c = NSClassFromString(@"T1PanelIdentity");
        SEL sel = NSSelectorFromString(@"localizedNameForPanelID:");
        id name = [c respondsToSelector:sel] ? ((id (*)(id, SEL, long long))objc_msgSend)(c, sel, [label substringFromIndex:6].longLongValue) : nil;
        return [name isKindOfClass:NSString.class] && [name length] ? name : label;
    }
    if (![label hasPrefix:@"x:"]) return PikoString(label);
    NSString *path = [label substringFromIndex:2];
    NSRange slash = [path rangeOfString:@"/" options:NSBackwardsSearch];
    NSString *key = [path substringFromIndex:slash.location + 1];
    return PikoXText([path substringToIndex:slash.location], key) ?: key;
}

/// A multi-select setting's value: the chosen values (an array, as Android's string set).
static NSArray<NSString *> *PikoChosen(NSString *key) {
    id v = [PikoDefaults() objectForKey:key];
    if ([v isKindOfClass:NSArray.class]) return v;
    if ([v isKindOfClass:NSString.class] && [v length]) return [v componentsSeparatedByString:@","];
    return @[];
}

/// A list row's choices: [value, label] pairs, or "locales" for the device's languages (code → name
/// in the app's language, sorted by name), as Android lists Locale.getAvailableLocales().
static NSArray<NSArray<NSString *> *> *PikoRowOptions(NSDictionary *row) {
    id o = row[@"options"];
    if (![o isEqual:@"locales"]) return o;
    static NSArray *locales;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
        for (NSString *ident in NSLocale.availableLocaleIdentifiers) {
            NSString *code = [NSLocale componentsFromLocaleIdentifier:ident][NSLocaleLanguageCode];
            NSString *name = code ? [NSLocale.currentLocale localizedStringForLanguageCode:code] : nil;
            if (name.length && !names[code]) names[code] = name;
        }
        NSArray *codes = [names keysSortedByValueUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        NSMutableArray *pairs = [NSMutableArray array];
        for (NSString *c in codes) [pairs addObject:@[c, [@"=" stringByAppendingString:names[c]]]];
        locales = pairs;
    });
    return locales;
}

/// Android's MultiSelectListPref (every choice with a checkmark) and ListPref (one choice).
@interface PikoMultiSelectViewController : UITableViewController
@end

@implementation PikoMultiSelectViewController {
    NSString *_key;
    NSArray<NSArray<NSString *> *> *_options;
    BOOL _single;
}

- (instancetype)initWithRow:(NSDictionary *)row {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _key = row[@"key"];
        _options = PikoRowOptions(row);
        _single = [row[@"kind"] integerValue] == PikoRowList;
        self.title = PikoOptionLabel(row[@"title"]);
    }
    return self;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!_single) return;
    NSString *v = [PikoDefaults() stringForKey:_key];
    for (NSUInteger i = 0; i < _options.count; i++)
        if ([_options[i][0] isEqualToString:v]) {
            [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:i inSection:0] atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
            break;
        }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return _options.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = PikoOptionLabel(_options[ip.row][1]);
    cell.textLabel.numberOfLines = 0;
    BOOL on = _single ? [_options[ip.row][0] isEqualToString:[PikoDefaults() stringForKey:_key]]
                      : [PikoChosen(_key) containsObject:_options[ip.row][0]];
    cell.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tableView deselectRowAtIndexPath:ip animated:YES];
    if (_single) {
        [PikoDefaults() setObject:_options[ip.row][0] forKey:_key];
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    NSMutableArray *chosen = [PikoChosen(_key) mutableCopy];
    NSString *v = _options[ip.row][0];
    if ([chosen containsObject:v]) [chosen removeObject:v];
    else [chosen addObject:v];
    [PikoDefaults() setObject:chosen forKey:_key];
    [tableView reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
}

@end

void PikoReaderClearCache(void);

static NSString *const PikoValueMark = @"\u2063";

static NSString *PikoAppend(NSString *desc, NSString *value) {
    if (!value.length) return desc;
    return [NSString stringWithFormat:@"%@%@%@", desc ?: @"", desc.length ? @"\n" : @"", [PikoValueMark stringByAppendingString:value]];
}

/// The summary with the row's current value (after PikoValueMark) on its own line in the tint colour, so it reads as
/// the value rather than as a stray label (as Android's preference summary sets it apart).
static id PikoSummary(NSString *desc, UIColor *tint) {
    if (!desc.length) return desc;  // [nil rangeOfString:] is {0, 0}, not NSNotFound
    NSRange mark = [desc rangeOfString:PikoValueMark options:NSBackwardsSearch];
    if (mark.location == NSNotFound) return desc;
    UIFont *plain = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    NSMutableAttributedString *a = [[NSMutableAttributedString alloc] initWithString:desc attributes:@{
        NSFontAttributeName : plain,
        NSForegroundColorAttributeName : UIColor.secondaryLabelColor }];
    NSUInteger from = NSMaxRange(mark);
    UIFontDescriptor *bd = [plain.fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold];
    UIFont *bold = (bd ? [UIFont fontWithDescriptor:bd size:0] : nil) ?: plain;
    [a addAttributes:@{ NSForegroundColorAttributeName : tint ?: UIColor.systemBlueColor, NSFontAttributeName : bold }
               range:NSMakeRange(from, desc.length - from)];
    [a deleteCharactersInRange:mark];
    return a;
}

/// Android's category icons (ic_vector_<name>) are X for iOS's vector images of the same name.
static UIImage *PikoCategoryIcon(NSString *android) {
    NSString *name = [android hasPrefix:@"ic_vector_"] ? [android substringFromIndex:10] : android;
    SEL sel = NSSelectorFromString(@"tfn_vectorImageNamed:fitsSize:fillColor:");
    UIImage *img = [UIImage respondsToSelector:sel]
        ? ((UIImage * (*)(id, SEL, NSString *, CGSize, UIColor *)) objc_msgSend)(UIImage.class, sel, name, CGSizeMake(24, 24), UIColor.labelColor)
        : nil;
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] ?: [UIImage systemImageNamed:@"gearshape"];
}

@implementation PikoSettingsViewController {
    NSDictionary *_category;            // nil: the root (Android's category list)
    NSArray<NSDictionary *> *_sections; // @{@"title", @"rows"}
    PikoNFBHost *_nfb;
    UISearchController *_search;
    BOOL _reloadQueued;
}

- (instancetype)init {
    return [self initWithCategory:nil];
}

- (instancetype)initWithCategory:(NSDictionary *)category {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _category = category;
        _nfb = [[PikoNFBHost alloc] initWithOwner:self];
        self.title = category ? PikoString(category[@"title"]) : @"Piko";
        [self rebuild];
        // NeoFreeBird's pickers and prompts store straight into the defaults: show what they chose.
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(defaultsChanged)
                                                   name:NSUserDefaultsDidChangeNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (_category) return;
    // Android's settings search: every row of every category.
    _search = [[UISearchController alloc] initWithSearchResultsController:nil];
    _search.searchResultsUpdater = (id<UISearchResultsUpdating>)self;
    _search.obscuresBackgroundDuringPresentation = NO;
    _search.hidesNavigationBarDuringPresentation = NO;
    // At the top of the list, as on Android: X's navigation bar doesn't draw a navigationItem.searchController.
    _search.searchBar.placeholder = PikoString(@"piko_settings_search_hint");
    _search.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    [_search.searchBar sizeToFit];
    self.tableView.tableHeaderView = _search.searchBar;
    // X's floating compose button stays over the settings on iPad (split view): room so the last rows clear it.
    self.tableView.contentInset = UIEdgeInsetsMake(0, 0, 96, 0);
    self.definesPresentationContext = YES;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self rebuild];
    [self.tableView reloadData];  // back from a list or one of NeoFreeBird's screens
}

- (void)defaultsChanged {
    if (_reloadQueued) return;
    _reloadQueued = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self->_reloadQueued = NO;
        if (!self.viewIfLoaded.window || self.presentedViewController) return;
        [self rebuild];
        [self.tableView reloadData];
    });
}

#pragma mark - Rows

/// A generated row; one NeoFreeBird does gets its registry entry, or is left out when NeoFreeBird is not there.
static NSDictionary *PikoResolve(NSDictionary *row) {
    NSArray<NSString *> *items = row[@"nfb"];
    if (!items) return row;
    NSString *page = nil;
    NSDictionary *entry = PikoNFBEntry(items.firstObject, &page);
    if (!entry) return nil;
    NSMutableDictionary *r = [row mutableCopy];
    r[@"nfbEntry"] = entry;
    r[@"nfbPage"] = page;
    return r;
}

/// A category's screen: Android's sections for it, then NeoFreeBird's own options that belong there.
- (NSArray<NSDictionary *> *)sectionsFor:(NSDictionary *)category {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *methods = category[@"sections"];
    for (NSDictionary *s in PikoSettingsLayout()) {
        if (![methods containsObject:s[@"section"]]) continue;
        NSMutableArray *rows = [NSMutableArray array];
        for (NSDictionary *row in s[@"rows"]) {
            NSDictionary *r = PikoResolve(row);
            if (r) [rows addObject:r];
        }
        NSString *title = PikoString(s[@"title"]);
        if ([s[@"section"] isEqualToString:@"About"]) {
            // Android's Patch Information page (SettingsAboutFragment): Version info, then its debug switch.
            NSString *x = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
            [rows insertObjects:@[
                @{ @"kind": @(PikoRowButton), @"title": @"piko_pref_app_version", @"value": x, @"key": @"piko_pref_app_version" },
                @{ @"kind": @(PikoRowButton), @"title": @"piko_title_piko_patches", @"value": @PIKO_VERSION, @"key": @"piko_title_piko_patches" },
                @{ @"kind": @(PikoRowButton), @"title": @"piko_changelogs_title", @"key": @"piko_changelogs_title" },
            ] atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 3)]];
            title = PikoString(@"piko_pref_version_info");
        }
        if ([s[@"section"] isEqualToString:@"Logging"]) {
            // Android writes the log to Download/Piko, where a file manager opens it; here it is shared.
            [rows addObject:@{ @"kind": @(PikoRowButton), @"title": @"x:T1Strings_T1Strings/SHARE_ACTION_LABEL",
                               @"value": PikoResponseLogURL().lastPathComponent, @"key": @"share_response_log" }];
        }
        if (rows.count) [out addObject:@{ @"title": title, @"rows": rows }];
        if ([s[@"section"] isEqualToString:@"Timeline"]) {
            // iOS only (PikoMediaSwipe.x): swiping from post to post in X's media viewer.
            [out addObject:@{ @"title": @"Media viewer swipes", @"rows": @[
                @{ @"kind": @(PikoRowSwitch), @"key": @"media_swipe", @"title": @"=Swipe between posts in the media viewer",
                   @"desc": @"=In the media viewer opened from a profile, swipe left or right past a post's last or first photo or video to open the account's next or previous post with media." },
                @{ @"kind": @(PikoRowList), @"key": @"media_swipe_elsewhere", @"title": @"=Media viewer opened outside a profile",
                   @"desc": @"=What the same swipe does in the media viewer opened from the home timeline, a post, search and everywhere else.",
                   @"options": @[ @[ @"off", @"=Off" ], @[ @"timeline", @"=Next post with media in that timeline" ],
                                  @[ @"poster", @"=The poster's posts with media" ] ] },
                @{ @"kind": @(PikoRowSwitch), @"key": @"media_swipe_include_reposts", @"title": @"=Include reposts and quoted posts",
                   @"desc": @"=Also swipe through reposts and the posts that posts quote." },
            ] }];
        }
    }
    for (NSString *method in methods) {
        for (NSString *page in PikoNFBPagesForSection(method)) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *e in [_nfb visibleEntries:page])
                if (!PikoNFBCoveredByAndroid(e)) [rows addObject:@{ @"nfbEntry": e, @"nfbPage": page, @"extra": @YES }];
            if (rows.count) [out addObject:@{ @"title": PikoNFBPageTitle(page), @"rows": rows }];
        }
    }
    return out;
}

- (void)rebuild {
    if (_category) {
        _sections = [self sectionsFor:_category];
        return;
    }
    NSString *query = [_search.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray *categories = [NSMutableArray array];
    NSMutableArray *found = [NSMutableArray array];
    for (NSDictionary *c in PikoSettingsRoot()) {
        NSArray *sections = [self sectionsFor:c];
        if (!sections.count) continue;
        [categories addObject:@{ @"category": c }];
        if (!query.length) continue;
        NSMutableArray *hits = [NSMutableArray array];
        for (NSDictionary *s in sections)
            for (NSDictionary *r in s[@"rows"]) {
                NSString *text = [NSString stringWithFormat:@"%@\n%@\n%@", [self titleOf:r], [self descOf:r] ?: @"", s[@"title"]];
                if ([text rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound)
                    [hits addObject:r];
            }
        if (hits.count) [found addObject:@{ @"title": PikoString(c[@"title"]), @"rows": hits }];
    }
    _sections = query.length ? found : @[ @{ @"title": @"", @"rows": categories } ];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)controller {
    [self rebuild];
    [self.tableView reloadData];
}

- (NSString *)titleOf:(NSDictionary *)row {
    if (row[@"category"]) return PikoString(row[@"category"][@"title"]);
    if (row[@"extra"]) return PikoNFBTitle(row[@"nfbEntry"]);
    NSString *t = PikoOptionLabel(row[@"title"]);
    // Android titles some rows with X for Android's own strings (tab_customization_screen_title): NeoFreeBird's
    // name for the same thing where iOS has none.
    if (row[@"nfbEntry"] && [t isEqualToString:row[@"title"]]) return PikoNFBTitle(row[@"nfbEntry"]);
    return t;
}

- (NSString *)descOf:(NSDictionary *)row {
    if (row[@"category"]) return row[@"category"][@"summary"] ? PikoString(row[@"category"][@"summary"]) : nil;
    NSDictionary *entry = row[@"nfbEntry"];
    NSString *desc = row[@"extra"] ? PikoNFBDetail(entry) : ([row[@"desc"] length] ? PikoOptionLabel(row[@"desc"]) : row[@"value"]);
    if (entry && !PikoNFBIsToggle(entry)) desc = PikoAppend(desc, [_nfb subtitle:entry page:row[@"nfbPage"]]);
    return desc;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return _sections.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSString *t = _sections[section][@"title"];
    return t.length ? t : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [_sections[section][@"rows"] count];
}

- (NSDictionary *)rowAt:(NSIndexPath *)ip {
    return _sections[ip.section][@"rows"][ip.row];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *row = [self rowAt:ip];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = [self titleOf:row];
    cell.textLabel.numberOfLines = 0;
    NSString *desc = [self descOf:row];
    NSString *key = row[@"key"];
    NSDictionary *entry = row[@"nfbEntry"];
    if (row[@"category"]) {
        cell.imageView.image = PikoCategoryIcon(row[@"category"][@"icon"]);
        cell.imageView.tintColor = UIColor.labelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessibilityIdentifier = row[@"category"][@"title"];
    } else if (entry && PikoNFBIsToggle(entry)) {
        UISwitch *sw = [UISwitch new];
        BOOL inverted = [[row[@"nfb"] firstObject] hasPrefix:@"!"];
        sw.on = PikoNFBBool(entry[@"key"]) != inverted;
        sw.accessibilityIdentifier = key ?: entry[@"key"];
        objc_setAssociatedObject(sw, @selector(nfbToggled:), row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sw addTarget:self action:@selector(nfbToggled:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (entry) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessibilityIdentifier = key ?: entry[@"key"] ?: entry[@"action"];
    } else {
        switch ([row[@"kind"] integerValue]) {
            case PikoRowSwitch: {
                UISwitch *sw = [UISwitch new];
                sw.on = [PikoDefaults() boolForKey:key];
                sw.accessibilityIdentifier = key;
                [sw addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            case PikoRowText:
                desc = PikoAppend(desc, [PikoDefaults() stringForKey:key]);
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            case PikoRowMulti: {
                NSMutableArray *names = [NSMutableArray array];
                NSArray *chosen = PikoChosen(key);
                for (NSArray *o in row[@"options"])
                    if ([chosen containsObject:o[0]]) [names addObject:PikoOptionLabel(o[1])];
                desc = PikoAppend(desc, [names componentsJoinedByString:@", "]);
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            case PikoRowList: {
                NSString *v = [PikoDefaults() stringForKey:key];
                for (NSArray *o in PikoRowOptions(row))
                    if ([o[0] isEqualToString:v]) desc = PikoAppend(desc, PikoOptionLabel(o[1]));
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            default:
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        cell.accessibilityIdentifier = key;
    }
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    id summary = PikoSummary(desc, self.view.tintColor);
    if ([summary isKindOfClass:NSAttributedString.class]) cell.detailTextLabel.attributedText = summary;
    else cell.detailTextLabel.text = summary;
    cell.detailTextLabel.numberOfLines = 0;
    return cell;
}

- (void)toggled:(UISwitch *)sw {
    [PikoDefaults() setBool:sw.on forKey:sw.accessibilityIdentifier];
}

/// A switch NeoFreeBird does: every key the Android setting stands for, through the page that owns it (so its side
/// effects run, as on NeoFreeBird's own screen).
- (void)nfbToggled:(UISwitch *)sw {
    NSDictionary *row = objc_getAssociatedObject(sw, @selector(nfbToggled:));
    NSArray<NSString *> *items = row[@"nfb"] ?: @[ row[@"nfbEntry"][@"key"] ];
    for (NSString *item in items) {
        NSString *page = nil;
        NSDictionary *entry = PikoNFBEntry(item, &page);
        if (entry) [_nfb setToggle:entry page:page on:sw.on != [item hasPrefix:@"!"]];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tableView deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *row = [self rowAt:ip];
    NSString *key = row[@"key"];
    NSInteger kind = [row[@"kind"] integerValue];
    if (row[@"category"]) {
        [self.navigationController pushViewController:[[PikoSettingsViewController alloc] initWithCategory:row[@"category"]] animated:YES];
    } else if (row[@"nfbEntry"]) {
        if (!PikoNFBIsToggle(row[@"nfbEntry"])) [_nfb perform:row[@"nfbEntry"] page:row[@"nfbPage"]];
    } else if ([key isEqualToString:@"country_blocked"]) {
        [self.navigationController pushViewController:[[PikoCountryPickerViewController alloc] initWithRow:row] animated:YES];
    } else if (kind == PikoRowText) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:PikoOptionLabel(row[@"title"])
                                                                   message:[row[@"desc"] length] ? PikoString(row[@"desc"]) : nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
            f.text = [PikoDefaults() stringForKey:key];
            f.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        [a addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
        __weak UIAlertController *wa = a;
        __weak typeof(self) weakSelf = self;
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *x) {
            [PikoDefaults() setObject:wa.textFields.firstObject.text ?: @"" forKey:key];
            [weakSelf.tableView reloadData];
            // The download subfolder is a Photos album (PikoAlbum.m), which needs full Photos access: asked for here,
            // where the user names it, never while downloading.
            if ([key isEqualToString:@"vid_subfolder"] && wa.textFields.firstObject.text.length &&
                [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite] == PHAuthorizationStatusNotDetermined)
                [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(__unused PHAuthorizationStatus st) {}];
        }]];
        [self presentViewController:a animated:YES completion:nil];
    } else if (kind == PikoRowMulti || kind == PikoRowList) {
        [self.navigationController pushViewController:[[PikoMultiSelectViewController alloc] initWithRow:row] animated:YES];
    } else if ([key isEqualToString:@"ads_show_hidden_posts_log"]) {
        [self showHiddenPostsLog];
    } else if ([key isEqualToString:@"export_pref"]) {
        [self exportSettingsFrom:[tableView cellForRowAtIndexPath:ip]];
    } else if ([key isEqualToString:@"import_pref"]) {
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeJSON, UTTypeText ] asCopy:YES];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    } else if ([key isEqualToString:@"reader_mode_cache"]) {
        PikoReaderClearCache();
    } else if ([key isEqualToString:@"reset_pref"]) {
        [self confirmReset];
    } else if ([key isEqualToString:@"import_login_token"]) {
        PikoLoginTokenImport(self, [tableView cellForRowAtIndexPath:ip]);
    } else if ([key isEqualToString:@"update_check_now"]) {
        PikoUpdatesCheckNow();
    } else if ([key isEqualToString:@"share_response_log"]) {
        NSURL *log = PikoResponseLogURL();
        if (![NSFileManager.defaultManager fileExistsAtPath:log.path]) {
            PikoToast([NSString stringWithFormat:@"%@: 0 B", log.lastPathComponent]);
            return;
        }
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[ log ] applicationActivities:nil];
        share.popoverPresentationController.sourceView = [tableView cellForRowAtIndexPath:ip] ?: self.view;
        [self presentViewController:share animated:YES completion:nil];
    } else if (row[@"value"]) {
        // Android: tapping a version copies it.
        UIPasteboard.generalPasteboard.string = row[@"value"];
        NSString *copied = PikoXText(@"T1Strings_T1Strings", @"COPIED_TO_CLIPBOARD_LABEL");
        PikoToast(copied ? [NSString stringWithFormat:@"%@: %@", copied, row[@"value"]] : row[@"value"]);
    } else if ([key isEqualToString:@"piko_changelogs_title"]) {
        PikoOpenChangelogs();
    } else if ([key isEqualToString:@"voice_post_record"]) {
        PikoVoicePostOpen();
    } else if ([key isEqualToString:@"feature_flags"]) {
        [self.navigationController pushViewController:PikoFeatureFlagsEditor() animated:YES];
    } else if ([key isEqualToString:@"import_flags"]) {
        PikoFeatureFlagsImport(self);
    } else if ([key isEqualToString:@"export_flags"]) {
        PikoFeatureFlagsExport(self, [tableView cellForRowAtIndexPath:ip]);
    } else if ([key isEqualToString:@"reset_flags"]) {
        PikoFeatureFlagsReset(self);
    } else if ([key isEqualToString:@"export_login_token"]) {
        PikoLoginTokenExport(self, [tableView cellForRowAtIndexPath:ip]);
    }
}

#pragma mark - Backup (Android's file: BackupPrefFragment / RestorePrefFragment)

- (void)say:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:message message:nil preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)exportSettingsFrom:(UIView *)source {
    // One file for both apps: Piko's settings, and NeoFreeBird's under Android's keys or as ios_<key>.
    NSMutableDictionary *all = [[NSUserDefaults.standardUserDefaults persistentDomainForName:@"piko"] ?: @{} mutableCopy];
    [all addEntriesFromDictionary:PikoNFBExport()];
    NSData *json = PikoBackupExport(all);
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy_MM_dd_HH_mm_ss";
    NSURL *file = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:[NSString stringWithFormat:@"backup_%@.json", [f stringFromDate:NSDate.date]]];
#ifdef PIKO_DEV
    // Dev builds: a copy the test rig reads over AFC.
    [json writeToFile:[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                          stringByAppendingPathComponent:@"piko-export.json"] atomically:YES];
#endif
    if (![json writeToURL:file atomically:YES]) {
        [self say:[NSString stringWithFormat:PikoString(@"piko_pref_export_failed"), @"Piko"]];
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[ file ] applicationActivities:nil];
    share.popoverPresentationController.sourceView = source ?: self.view;
    __weak typeof(self) weakSelf = self;
    share.completionWithItemsHandler = ^(__unused UIActivityType type, BOOL completed, __unused NSArray *items, NSError *error) {
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        if (completed) [weakSelf say:PikoString(@"piko_pref_export_success")];
        else if (error) [weakSelf say:[NSString stringWithFormat:PikoString(@"piko_pref_export_failed"), @"Piko"]];
    };
    [self presentViewController:share animated:YES completion:nil];
}

- (void)documentPicker:(__unused UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) {
        [self say:PikoString(@"piko_pref_import_no_uri")];
        return;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSDictionary *values = PikoBackupParse([NSData dataWithContentsOfURL:url]);
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!values) {
        [self say:[NSString stringWithFormat:PikoString(@"piko_pref_import_failed"), @"Piko"]];
        return;
    }
    NSSet *nfb = PikoNFBImport(values);
    NSUserDefaults *d = PikoDefaults();
    [values enumerateKeysAndObjectsUsingBlock:^(NSString *k, id v, __unused BOOL *stop) {
        if (![nfb containsObject:k]) [d setObject:v forKey:k];
    }];
    [self rebuild];
    [self.tableView reloadData];
    [self say:PikoString(@"piko_pref_import_success")];
}

- (void)confirmReset {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:PikoString(@"piko_pref_reset_settings")
                                                               message:nil
                                                        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:PikoString(@"piko_dialog_delete_title")
                                          style:UIAlertActionStyleDestructive
                                        handler:^(__unused UIAlertAction *x) {
        // Back to the defaults (registered separately, so they stay); the core gets them at once.
        NSUserDefaults *d = PikoDefaults();
        for (NSString *k in [[NSUserDefaults.standardUserDefaults persistentDomainForName:@"piko"] allKeys]) [d removeObjectForKey:k];
        PikoNFBReset();
        [weakSelf rebuild];
        [weakSelf.tableView reloadData];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

/// HiddenPostsLog.showDialog: time, reason, @user, then the text.
- (void)showHiddenPostsLog {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSArray<NSString *> *f in PikoHiddenLogEntries()) {
        NSString *head = [NSString stringWithFormat:@"%@  %@  @%@", f[0], f[1], f[2]];
        [lines addObject:f[3].length ? [NSString stringWithFormat:@"%@\n%@", head, f[3]] : head];
    }
    NSString *msg = lines.count ? [lines componentsJoinedByString:@"\n\n"] : PikoString(@"piko_pref_hidden_posts_log_empty");
    UIAlertController *a = [UIAlertController alertControllerWithTitle:PikoString(@"piko_pref_hidden_posts_log")
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:PikoString(@"piko_pref_hidden_posts_log_clear")
                                          style:UIAlertActionStyleDestructive
                                        handler:^(__unused UIAlertAction *x) { PikoHiddenLogClear(); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#ifdef PIKO_DEV
// Dev builds: an uncaught exception's reason and stack go to Documents/piko-crash.txt before the app dies.
static void PikoDevException(NSException *e) {
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *text = [NSString stringWithFormat:@"%@\n%@: %@\n%@\n", NSDate.date, e.name, e.reason,
                      [e.callStackSymbols componentsJoinedByString:@"\n"]];
    [text writeToFile:[dir stringByAppendingPathComponent:@"piko-crash.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
__attribute__((constructor)) static void PikoDevExceptionInit(void) {
    NSSetUncaughtExceptionHandler(PikoDevException);
}
#endif
