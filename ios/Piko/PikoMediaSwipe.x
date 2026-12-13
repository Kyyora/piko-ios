// Profile media swipe: in X's own media viewer opened from a post on someone's profile, swiping left past the
// post's last photo or video opens the next post with media (right, past the first: the previous one), post
// after post, as X's gallery used to. Everything else is X's viewer as it is (reply, like, repost, bookmark,
// sound, its own swipes between a post's photos).
//
// The swipe is a page turn under the finger: a still of the viewer follows it and the next post's photo comes in
// beside it (fetched ahead while the viewer is up). Once let go past the turn, the next post is opened as a tap
// on it does, under that cover: the viewer closes, the profile's timeline shows that post and its media is
// tapped (X's own path); the cover goes once X's viewer is up. Swipes steeper than 45° stay X's (closing the
// viewer). Near the end of what the timeline has loaded, it asks for the next page (by scrolling it to its
// bottom, as a person would).
// From the viewer opened anywhere else (the home timeline, a post, search), it is X's by default (X's own swipe on a
// video opens the poster's profile, ImmersiveProfileSwipePluginView); it can go
// to the next post with media in that same timeline, or to the poster's media: under the cover, the poster's
// profile opens, and the post after the one on screen there (or its first post with media) is opened; from there
// on it is the profile swipe. Promoted posts are skipped.
// Settings (iOS only, "Media swiping"): media_swipe (all of it), media_swipe_elsewhere ("x", "timeline",
// "poster"), and media_swipe_include_reposts, which adds reposts and the posts they quote; that one is also in the
// viewer's "…" menu.
//
// Nothing is kept but the post on screen: the order is read from the timeline at each swipe.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "PikoBridge.h"
#import "PikoMenu.h"

@interface T1StatusPhotoVideoForwardView : UIView
@property (readonly, nonatomic) id viewModel;
- (void)_t1_mediaTapActionAtIndex:(unsigned long long)index;
- (id)imageAtIndex:(long long)index;
@end

static NSString *const PMSWRepostsKey = @"media_swipe_include_reposts";
static NSString *const PMSWEnabledKey = @"media_swipe";
static NSString *const PMSWElsewhereKey = @"media_swipe_elsewhere";

/// media_swipe_elsewhere's choices, as Piko's settings name them.
static NSArray<NSArray<NSString *> *> *PMSWElsewhereOptions(void) {
    return @[ @[ @"x", @"X default (videos open the account's Videos tab)" ], @[ @"timeline", @"Next media in this feed" ],
              @[ @"poster", @"More media from the same account" ] ];
}

static id PMSWValue(id obj, NSString *key) {
    if (!obj || obj == NSNull.null || ![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused id e) {
        return nil;
    }
}

static BOOL PMSWFlag(id obj, NSString *name, BOOL otherwise) {
    SEL sel = NSSelectorFromString(name);
    return obj && [obj respondsToSelector:sel] ? ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel) : otherwise;
}

/// A Piko string, or English while the string is not in Piko's tables yet.
static NSString *PMSWText(NSString *key, NSString *english) {
    NSString *s = PikoString(key);
    return s.length && ![s isEqualToString:key] ? s : english;
}

static void PMSWLog(NSString *line) {
#ifdef PIKO_DEV
    PikoMenuLog([@"media swipe: " stringByAppendingString:line]);
#endif
}

#pragma mark - The profile's posts

/// A post with media in the profile's timeline.
@interface PMSWPost : NSObject
@property (nonatomic) long long statusID;
@property (nonatomic) NSInteger mediaCount;
@property (nonatomic) BOOL fromOthers;  // a repost, or the post a quote shows
@property (nonatomic, strong) NSIndexPath *path;
@property (nonatomic, strong) id status;
@end

@implementation PMSWPost
@end

/// The post a timeline item shows: the item itself or the post it wraps.
static id PMSWStatus(id item) {
    for (id o in @[ item ?: NSNull.null, PMSWValue(item, @"status") ?: NSNull.null, PMSWValue(item, @"tweet") ?: NSNull.null,
                    PMSWValue(item, @"statusViewModel") ?: NSNull.null, PMSWValue(item, @"twitterStatus") ?: NSNull.null ])
        if ([PMSWValue(o, @"statusID") longLongValue] > 0) return o;
    return nil;
}

/// The post a status shows (the reposted one for a repost).
static id PMSWShown(id status) {
    return PMSWValue(status, @"representedStatus") ?: status;
}

static NSArray *PMSWMedia(id status) {
    NSArray *media = PMSWValue(PMSWValue(status, @"entities"), @"media");
    if (![media isKindOfClass:NSArray.class] || !media.count) media = PMSWValue(status, @"representedMediaEntities");
    return [media isKindOfClass:NSArray.class] ? media : nil;
}

/// Whether a post's photo is a video or GIF.
static BOOL PMSWIsVideo(id status, NSInteger index) {
    NSArray *media = PMSWMedia(status);
    if (index < 0 || index >= (NSInteger)media.count) return NO;
    NSInteger type = [PMSWValue(media[index], @"mediaType") integerValue];
    return type == 2 || type == 3;
}

/// How many lines a post's text takes under its photo in X's viewer (roughly: links are shortened there).
static NSInteger PMSWCaptionLines(id status, CGFloat width) {
    NSString *text = [PMSWValue(status, @"text") description];
    if (!text.length) return 0;
    NSRegularExpression *link = [NSRegularExpression regularExpressionWithPattern:@"\\s*https?://\\S+" options:0 error:nil];
    text = [link stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length) return 0;
    UIFont *font = [UIFont systemFontOfSize:14];
    CGRect r = [text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName : font} context:nil];
    return MAX(1, (NSInteger)lround(r.size.height / font.lineHeight));
}

static NSInteger PMSWMediaCount(id status) {
    return (NSInteger)PMSWMedia(status).count;
}

/// The address of a post's photo (for a video, its still).
static NSURL *PMSWMediaURL(id status, NSInteger index) {
    NSArray *media = PMSWMedia(status);
    if (index < 0 || index >= (NSInteger)media.count) return nil;
    for (NSString *key in @[ @"mediaURL", @"mediaURLHTTPS", @"mediaUrl" ]) {
        id u = PMSWValue(media[index], key);
        NSString *str = [u isKindOfClass:NSURL.class] ? [(NSURL *)u absoluteString] : ([u isKindOfClass:NSString.class] ? u : nil);
        if (!str.length) continue;
        if ([str hasPrefix:@"http://"]) str = [@"https://" stringByAppendingString:[str substringFromIndex:7]];
        if ([str containsString:@"pbs.twimg.com"] && ![str containsString:@"?"]) str = [str stringByAppendingString:@"?name=medium"];
        NSURL *url = [NSURL URLWithString:str];
        if (url) return url;
    }
    return nil;
}

static void PMSWAdd(id status, BOOL fromOthers, NSIndexPath *path, NSMutableArray *out, NSMutableSet *seen) {
    long long sid = [PMSWValue(status, @"statusID") longLongValue];
    NSInteger count = PMSWMediaCount(status);
    if (sid <= 0 || count <= 0 || [seen containsObject:@(sid)]) return;
    [seen addObject:@(sid)];
    PMSWPost *p = [PMSWPost new];
    p.statusID = sid;
    p.mediaCount = count;
    p.fromOthers = fromOthers;
    p.path = path;
    p.status = status;
    [out addObject:p];
}

/// The posts with media a timeline has loaded, in its order: the account's own, and (marked fromOthers) its
/// reposts and the posts its posts quote.
static NSArray<PMSWPost *> *PMSWPosts(UIViewController *timeline, long long owner) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSArray *sections = PMSWValue(timeline, @"sections");
    if (![sections isKindOfClass:NSArray.class]) return out;
    for (NSUInteger s = 0; s < sections.count; s++) {
        NSArray *items = [sections[s] isKindOfClass:NSArray.class] ? sections[s] : PMSWValue(sections[s], @"items");
        if (![items isKindOfClass:NSArray.class]) continue;
        for (NSUInteger i = 0; i < items.count; i++) {
            id status = PMSWStatus(items[i]);
            id shown = PMSWShown(status);
            if (!shown || PMSWValue(items[i], @"promotedContent") || PMSWValue(status, @"promotedContent")) continue;
            NSIndexPath *path = [NSIndexPath indexPathForRow:(NSInteger)i inSection:(NSInteger)s];
            // On a profile, "from others" is anyone but its account; elsewhere (owner 0), a repost and a quoted post.
            long long author = [PMSWValue(shown, @"fromUserID") longLongValue];
            BOOL repost = [PMSWValue(shown, @"statusID") longLongValue] != [PMSWValue(status, @"statusID") longLongValue];
            PMSWAdd(shown, owner > 0 ? author != owner : repost, path, out, seen);
            id quoted = PMSWValue(shown, @"quotedStatus");
            if (quoted) PMSWAdd(quoted, owner <= 0 || [PMSWValue(quoted, @"fromUserID") longLongValue] != owner, path, out, seen);
        }
    }
    return out;
}

#pragma mark - Session

@class PMSWSwipe;

/// The viewer opened from a profile post, and where it stands in the profile.
@interface PMSWSession : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIViewController *timeline;
@property (nonatomic) long long owner;
@property (nonatomic) long long statusID;  // the post the viewer opened on
@property (nonatomic) NSInteger mediaCount;
@property (nonatomic, weak) UIViewController *viewer;
@property (nonatomic, weak) UIPanGestureRecognizer *pan;
@property (nonatomic) BOOL moving;
@property (nonatomic) CFAbsoluteTime lastLoadAt;
@property (nonatomic, copy) void (^onViewer)(void);  // X's viewer for the next post is up
@property (nonatomic, strong) PMSWSwipe *swipe;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *images;  // the neighbours' photos
// Opened outside a profile: a swipe goes to the poster's profile (`timeline` is where the viewer was opened).
@property (nonatomic) BOOL fromElsewhere;
@property (nonatomic, strong) id author, account;
// Opened outside a profile (and not yet moved into one): what the swipe does there follows media_swipe_elsewhere,
// which can change while the viewer is up ("…" menu). `off`: X's own swipe.
@property (nonatomic) BOOL outside, off;
@property (nonatomic, weak) UIViewController *feed;
@property (nonatomic, strong) id shown;  // the post on screen
@property (nonatomic) CGPoint touchAt;  // the last touch on the viewer (screen), for its "…" menu
@property (nonatomic) CFAbsoluteTime touchTime;
@end

static PMSWSession *gPMSWSession;
static BOOL gPMSWReplaying;  // the session opening the next post itself

static UIViewController *PMSWController(UIResponder *r, Class cls) {
    for (; r; r = r.nextResponder)
        if ([r isKindOfClass:cls]) return (UIViewController *)r;
    return nil;
}

static UIViewController *PMSWProfile(UIViewController *timeline) {
    Class profile = objc_getClass("T1ProfileViewController");
    if (!profile) return nil;
    UIViewController *p = PMSWController(timeline, profile);
    for (UIViewController *c = timeline; c && !p; c = c.parentViewController)
        if ([c isKindOfClass:profile]) p = c;
    return p;
}

/// The screen on top: presented screens, then the shown tab and the top of navigation stacks.
static UIViewController *PMSWTop(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    for (int guard = 0; top && guard < 32; guard++) {
        UIViewController *next = nil;
        if (top.presentedViewController && !top.presentedViewController.isBeingDismissed) next = top.presentedViewController;
        else if ([top isKindOfClass:UINavigationController.class]) next = ((UINavigationController *)top).topViewController;
        else if ([top isKindOfClass:UITabBarController.class]) next = ((UITabBarController *)top).selectedViewController;
        if (!next || next == top) break;
        top = next;
    }
    return top;
}

/// The view controller in a screen that answers `name` (X's viewer sits inside a host).
static UIViewController *PMSWAnswering(UIViewController *vc, NSString *name, int depth) {
    if (!vc || depth > 6) return nil;
    if ([vc respondsToSelector:NSSelectorFromString(name)]) return vc;
    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *found = PMSWAnswering(c, name, depth + 1);
        if (found) return found;
    }
    return nil;
}

/// X's viewer's photo: its largest visible image.
static UIImageView *PMSWLargestImage(UIView *root) {
    if (!root.window) return nil;
    UIImageView *best = nil;
    CGFloat bestArea = root.window.bounds.size.width * root.window.bounds.size.height * 0.15;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (v.hidden || v.alpha < 0.01) continue;
        if ([v isKindOfClass:UIImageView.class] && ((UIImageView *)v).image) {
            CGRect seen = CGRectIntersection([v convertRect:v.bounds toView:nil], v.window.bounds);
            CGFloat area = CGRectIsNull(seen) ? 0 : seen.size.width * seen.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = (UIImageView *)v;
            }
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return best;
}

/// The part of an image view its image covers, in `into`'s coordinates.
static CGRect PMSWDrawnRect(UIImageView *v, UIView *into) {
    CGRect b = v.bounds;
    CGSize size = v.image.size;
    if (size.width > 0 && size.height > 0 && v.contentMode == UIViewContentModeScaleAspectFit) {
        CGFloat k = MIN(b.size.width / size.width, b.size.height / size.height);
        CGSize fit = CGSizeMake(size.width * k, size.height * k);
        b = CGRectMake(CGRectGetMidX(b) - fit.width / 2, CGRectGetMidY(b) - fit.height / 2, fit.width, fit.height);
    }
    return [into convertRect:b fromView:v];
}

/// Where a playing video in X's viewer is drawn (its player layer's picture), in the window; null if none.
static CGRect PMSWDrawnVideo(UIView *root) {
    Class playerLayer = NSClassFromString(@"AVPlayerLayer");
    if (!playerLayer || !root.window) return CGRectNull;
    CGRect best = CGRectNull;
    CGFloat bestArea = 0;
    NSMutableArray<CALayer *> *stack = [NSMutableArray arrayWithObject:root.layer];
    while (stack.count) {
        CALayer *l = stack.lastObject;
        [stack removeLastObject];
        if (l.hidden || l.opacity < 0.01) continue;
        if ([l isKindOfClass:playerLayer]) {
            id value = PMSWValue(l, @"videoRect");
            CGRect r = [value isKindOfClass:NSValue.class] ? [value CGRectValue] : CGRectZero;
            if (r.size.width > 1 && r.size.height > 1) {
                r = [l convertRect:r toLayer:root.window.layer];
                if (r.size.width * r.size.height > bestArea) {
                    bestArea = r.size.width * r.size.height;
                    best = r;
                }
            }
        }
        [stack addObjectsFromArray:l.sublayers ?: @[]];
    }
    return best;
}

/// Where X's viewer lays out media, in `into`'s coordinates (measured on X 11.x):
/// - a video: the screen above the bottom bar;
/// - a photo that leaves room for the post's text: between the top bar and that text, which ends 76 pt above the
///   bottom bar and grows 17 pt a line (two at most), so more text lifts the photo;
/// - a taller photo (`tall`): X tucks the text away and centres the photo lower, in the screen above the bar.
/// The height of X's bottom bar in the viewer (play/pause, speed, sound … for a video), from the screen's bottom.
static CGFloat PMSWBottomBar(UIView *root, UIWindow *window) {
    CGFloat bar = window.safeAreaInsets.bottom + 49;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([NSStringFromClass(v.class) hasSuffix:@"BottomBarControls"]) {
            CGFloat h = v.bounds.size.height;
            if (h > 20 && h < window.bounds.size.height / 3) bar = h;
            break;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return bar;
}

/// `into` covers the screen; the area is worked out in its own space, as converting from X's window can come out
/// scaled (seen opening media from a feed).
static CGRect PMSWMediaArea(UIView *root, UIView *into, BOOL video, BOOL tall, NSInteger lines, BOOL pages) {
    UIWindow *window = into.window ?: root.window;
    if (!window) return into.bounds;
    CGSize screen = into.bounds.size;
    CGFloat bar = PMSWBottomBar(root, window);
    CGFloat barTop = screen.height - bar, top = 0;
    if (!video) {
        // Measured: no text is a 12.4 pt shorter block; a post with more than one photo has its page dots
        // (28 pt) under the photo.
        CGFloat text = lines <= 0 ? 40.4 : 52.8 + 17 * MIN(lines, 2);
        if (pages) text += 28;
        if (tall) top = window.safeAreaInsets.top - 19;
        else {
            top = window.safeAreaInsets.top + 60;
            barTop = MAX(barTop - 76 - text, top + 100);
        }
    }
    return CGRectMake(0, top, screen.width, barTop - top);
}

/// Where X will show its photo, in the window, read from its zoom view's own layout (so not thrown off while X's
/// viewer is still animating in); null until it is laid out.
static CGRect PMSWLaidOutPhoto(UIView *root) {
    UIImageView *img = PMSWLargestImage(root);
    UIWindow *window = root.window;
    if (!img || !window) return CGRectNull;
    for (UIView *v = img.superview; v && v != root; v = v.superview)
        if ([v isKindOfClass:UIScrollView.class]) {
            UIScrollView *sv = (UIScrollView *)v;
            if (!CGSizeEqualToSize(sv.bounds.size, window.bounds.size) || sv.zoomScale > sv.minimumZoomScale + 0.01) return CGRectNull;
            CGRect r = PMSWDrawnRect(img, sv);
            return CGRectOffset(r, -sv.bounds.origin.x, -sv.bounds.origin.y);
        }
    return CGRectNull;
}

/// Where X puts media of `size` in `area`: fitted, or for a video filling it when that crops little (as 9:16).
static CGRect PMSWPlaceIn(CGSize size, CGRect area, BOOL video) {
    if (size.width <= 0 || size.height <= 0 || CGRectIsEmpty(area)) return area;
    CGFloat fit = MIN(area.size.width / size.width, area.size.height / size.height);
    CGFloat fill = MAX(area.size.width / size.width, area.size.height / size.height);
    CGFloat k = video && fit / fill > 0.88 ? fill : fit;
    CGSize s = CGSizeMake(size.width * k, size.height * k);
    return CGRectMake(CGRectGetMidX(area) - s.width / 2, CGRectGetMidY(area) - s.height / 2, s.width, s.height);
}

/// Whether a photo in the viewer is zoomed in (then a swipe pans it).
static BOOL PMSWZoomed(UIView *root) {
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (v.hidden) continue;
        if ([v isKindOfClass:UIScrollView.class]) {
            UIScrollView *sv = (UIScrollView *)v;
            if (sv.maximumZoomScale > sv.minimumZoomScale && sv.zoomScale > sv.minimumZoomScale + 0.01) return YES;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return NO;
}

/// iOS's rubber band: how far a view goes when dragged d past its end.
static CGFloat PMSWRubber(CGFloat d, CGFloat w) {
    CGFloat a = fabs(d);
    return copysign((1 - 1 / (a * 0.55 / MAX(w, 1) + 1)) * w, d);
}

/// On the page while the poster's profile opens: a spinner over their @name.
static UIView *PMSWWaiting(UIView *page, id author) {
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = UIColor.whiteColor;
    [spinner startAnimating];
    UILabel *name = [UILabel new];
    NSString *handle = [PMSWValue(author, @"username") description] ?: [PMSWValue(author, @"screenName") description];
    name.text = handle.length ? [@"@" stringByAppendingString:handle] : nil;
    name.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    name.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ spinner, name ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 10;
    [stack sizeToFit];
    CGSize size = [stack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    stack.frame = CGRectMake(0, 0, size.width, size.height);
    stack.center = CGPointMake(CGRectGetMidX(page.bounds), CGRectGetMidY(page.bounds));
    [page addSubview:stack];
    return stack;
}

/// One swipe: the cover over the screen, the viewer's still and the next post's page in it.
@interface PMSWSwipe : NSObject
@property (nonatomic) NSInteger step;  // 1: next post, -1: previous
@property (nonatomic, strong) PMSWPost *next;  // nil: nothing that way (yet)
@property (nonatomic) NSInteger index;
@property (nonatomic, copy) NSString *key;
@property (nonatomic, strong) UIWindow *cover;
@property (nonatomic, strong) UIView *stage, *picture, *page;
@property (nonatomic, strong) UIImageView *photo;
@property (nonatomic) CGFloat offset;
@property (nonatomic) CGRect area, tallArea;  // where X lays out media (a tall photo: tallArea)
@property (nonatomic) BOOL video;
@property (nonatomic) BOOL toProfile;  // the next post is found once the poster's profile is open
@property (nonatomic, strong) UIView *waiting;  // shown on that page meanwhile
@property (nonatomic) BOOL letGo, slid, ready, done, failed;
@end

@implementation PMSWSwipe
@end

static NSString *PMSWKey(long long statusID, NSInteger index) {
    return [NSString stringWithFormat:@"%lld/%ld", statusID, (long)index];
}

@implementation PMSWSession

/// The photo or video of the post the viewer shows (-1: not known).
- (NSInteger)mediaIndex {
    UIViewController *v = PMSWAnswering(self.viewer, @"currentMediaIndexForTransition", 0);
    if (!v) return -1;
    return (NSInteger)((long long (*)(id, SEL))objc_msgSend)(v, NSSelectorFromString(@"currentMediaIndexForTransition"));
}

/// Whether the viewer still shows the post it opened on (X's viewer can scroll on to others).
- (BOOL)onOpenedPost {
    UIViewController *v = PMSWAnswering(self.viewer, @"isOnFirstCard", 0);
    return !v || PMSWFlag(v, @"isOnFirstCard", YES);
}

- (void)attachTo:(UIViewController *)viewer {
    self.viewer = viewer;
    void (^ready)(void) = self.onViewer;
    self.onViewer = nil;
    if (ready) ready();
    [self prefetch];
    if (self.pan.view == viewer.view) return;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
    pan.delegate = self;
    pan.maximumNumberOfTouches = 1;
    pan.cancelsTouchesInView = NO;
    pan.delaysTouchesBegan = NO;
    [viewer.view addGestureRecognizer:pan];
    self.pan = pan;
    PMSWLog([NSString stringWithFormat:@"attached to %@ (post %lld, %ld media)", NSStringFromClass(viewer.class), self.statusID, (long)self.mediaCount]);
#ifdef PIKO_DEV
    // What X shows around the media (the account row among it), once it's laid out.
    __weak UIViewController *weakViewer = viewer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *root = weakViewer.view;
        if (!root.window) return;
        NSMutableString *info = [NSMutableString string];
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
        while (stack.count) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            NSString *name = NSStringFromClass(v.class);
            if ([name hasSuffix:@"PluginView"] || [name containsString:@"Author"] || [name containsString:@"Attribution"])
                [info appendFormat:@" %@ y=%.0f h=%.0f a=%.2f%@;", [name componentsSeparatedByString:@"Swift"].lastObject,
                                   [v convertRect:v.bounds toView:nil].origin.y, v.bounds.size.height, v.alpha, v.hidden ? @" hidden" : @""];
            [stack addObjectsFromArray:v.subviews];
        }
        PMSWLog([@"viewer parts:" stringByAppendingString:info]);
    });
#endif
}

/// Readies the page for the next post: where X will lay its photo or video out.
- (void)lay:(PMSWSwipe *)sw {
    UIView *root = self.viewer.view ?: sw.stage;
    sw.video = PMSWIsVideo(sw.next.status, sw.index);
    NSInteger lines = sw.video ? 0 : PMSWCaptionLines(sw.next.status, sw.stage.bounds.size.width - 16);
    sw.area = PMSWMediaArea(root, sw.stage, sw.video, NO, lines, sw.next.mediaCount > 1);
    sw.tallArea = PMSWMediaArea(root, sw.stage, sw.video, YES, lines, sw.next.mediaCount > 1);
    PMSWLog([NSString stringWithFormat:@"swipe to post %lld: %@, %ld text lines, area %@ (X window %@, stage %@)", sw.next.statusID,
                                       sw.video ? @"video" : @"photo", (long)lines, NSStringFromCGRect(sw.area),
                                       NSStringFromCGRect(root.window.bounds), NSStringFromCGRect(sw.stage.bounds)]);
    [self place:sw];
}

/// The next post's photo (a video's still), placed where X will show it.
- (void)place:(PMSWSwipe *)sw {
    CGSize size = sw.photo.image.size;
    CGFloat high = size.width > 0 ? sw.area.size.width * size.height / size.width : 0;
    BOOL tall = !sw.video && high > sw.area.size.height * 0.91;  // X then tucks the post's text away
    sw.photo.frame = PMSWPlaceIn(size, tall ? sw.tallArea : sw.area, sw.video);
}

#pragma mark Posts around

/// The post `step` posts away from the one on screen (nil: none loaded), asking for more near the end.
- (PMSWPost *)postAt:(NSInteger)step {
    UIViewController *timeline = self.timeline;
    if (!timeline || self.fromElsewhere) return nil;
    BOOL reposts = [PikoDefaults() boolForKey:PMSWRepostsKey];
    NSMutableArray<PMSWPost *> *posts = [NSMutableArray array];
    for (PMSWPost *p in PMSWPosts(timeline, self.owner))
        if (reposts || !p.fromOthers || p.statusID == self.statusID) [posts addObject:p];
    NSInteger at = -1;
    for (NSUInteger i = 0; i < posts.count; i++)
        if (posts[i].statusID == self.statusID) at = (NSInteger)i;
    if (at < 0) return nil;
    NSInteger target = at + step;
    if (step > 0 && target + 3 >= (NSInteger)posts.count) [self loadMore];
    return target >= 0 && target < (NSInteger)posts.count ? posts[target] : nil;
}

/// Fetches the photos either side ahead, so a swipe shows them at once.
- (void)prefetch {
    if (self.off) return;
    if (!self.images) self.images = [NSMutableDictionary dictionary];
    for (NSNumber *n in @[ @1, @-1 ]) {
        PMSWPost *p = [self postAt:n.integerValue];
        NSInteger index = n.integerValue > 0 ? 0 : p.mediaCount - 1;
        NSString *key = p ? PMSWKey(p.statusID, index) : nil;
        NSURL *url = key && !self.images[key] ? PMSWMediaURL(p.status, index) : nil;
        if (!url) continue;
        __weak typeof(self) weakSelf = self;
        NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:15];
        [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
            image = [image imageByPreparingForDisplay] ?: image;
            if (!image) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) s = weakSelf;
                if (!s) return;
                if (s.images.count >= 8) [s.images removeAllObjects];
                s.images[key] = image;
                if ([s.swipe.key isEqualToString:key] && !s.swipe.photo.image) {
                    s.swipe.photo.image = image;
                    [s place:s.swipe];
                }
            });
        }] resume];
    }
}

/// Asks the profile's timeline for its next page, as reaching its end does.
- (void)loadMore {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    UIScrollView *list = PMSWValue(self.timeline, @"dataViewIfLoaded");
    if (![list isKindOfClass:UIScrollView.class] || now - self.lastLoadAt < 1.5) return;
    self.lastLoadAt = now;
    UIEdgeInsets inset = list.adjustedContentInset;
    CGFloat bottom = MAX(-inset.top, list.contentSize.height - list.bounds.size.height + inset.bottom);
    [list setContentOffset:CGPointMake(list.contentOffset.x, bottom) animated:NO];
    PMSWLog(@"load more");
}

#pragma mark The swipe

/// Sideways only (flatter than 45°), at the post's ends (X's own swipes between its photos stay), unzoomed.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (g != self.pan) return YES;
    if (self.off || self.moving || self.swipe || !self.timeline || !self.viewer || ![self onOpenedPost]) return NO;
    CGPoint t = [self.pan translationInView:g.view], v = [self.pan velocityInView:g.view];
    CGFloat x = t.x + v.x * 0.03, y = t.y + v.y * 0.03;
    if (fabs(x) <= fabs(y) || x == 0) return NO;
    if (PMSWZoomed(g.view)) return NO;
    NSInteger at = [self mediaIndex];
    if (x < 0) return at >= 0 ? at >= self.mediaCount - 1 : self.mediaCount <= 1;
    return at >= 0 ? at <= 0 : self.mediaCount <= 1;
}

/// A video's scrubber (X's T1MediaSlider) or any other slider under the touch, with some room around its thin bar.
static BOOL PMSWOnSlider(UIView *root, UITouch *touch) {
    for (UIView *v = touch.view; v && v != root; v = v.superview) {
        NSString *name = NSStringFromClass(v.class);
        if ([v isKindOfClass:UISlider.class] || [name containsString:@"Slider"] || [name containsString:@"Scrub"]) return YES;
    }
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count) {
        UIView *v = queue.lastObject;
        [queue removeLastObject];
        if (v.hidden || v.alpha < 0.01) continue;
        if ([v isKindOfClass:UISlider.class]) {
            CGRect around = CGRectInset(v.bounds, -12, MIN(0, (v.bounds.size.height - 60) / 2));  // at least 60 pt tall
            if (CGRectContainsPoint(around, [touch locationInView:v])) return YES;
            continue;
        }
        [queue addObjectsFromArray:v.subviews];
    }
    return NO;
}

/// Not from a video's scrubber, nor X's bottom bar and just above it (where the scrubber sits): seeking stays X's.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    if (g != self.pan) return YES;
    UIWindow *window = g.view.window;
    self.touchAt = [touch locationInView:nil];
    self.touchTime = CFAbsoluteTimeGetCurrent();
    CGFloat y = self.touchAt.y;
    if (window && y > window.bounds.size.height - PMSWBottomBar(g.view, window) - 34) {
        PMSWLog([NSString stringWithFormat:@"touch at y %.0f, on X's bottom bar: no swipe", y]);
        return NO;
    }
    if (!PMSWOnSlider(g.view, touch)) return YES;
    PMSWLog(@"touch on a slider: no swipe");
    return NO;
}

/// X's own drags (closing the viewer, its photo pager) wait until this one has passed on a swipe.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return g == self.pan && [other isKindOfClass:UIPanGestureRecognizer.class] && other.view.window == g.view.window;
}

- (void)panned:(UIPanGestureRecognizer *)g {
    CGFloat dx = [g translationInView:g.view].x, vx = [g velocityInView:g.view].x;
    switch (g.state) {
        case UIGestureRecognizerStateBegan:
            [self beginSwipe:(dx < 0 || (dx == 0 && vx < 0)) ? 1 : -1];
            [self drag:dx];
            break;
        case UIGestureRecognizerStateChanged:
            [self drag:dx];
            break;
        case UIGestureRecognizerStateEnded:
            [self letGo:dx velocity:vx cancelled:NO];
            break;
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            [self letGo:dx velocity:vx cancelled:YES];
            break;
        default:
            break;
    }
}

/// A cover over everything: a still of the viewer, and beside it the next post's photo on the viewer's colour.
- (void)beginSwipe:(NSInteger)step {
    UIViewController *viewer = self.viewer;
    UIWindow *window = viewer.view.window;
    UIView *shot = [window snapshotViewAfterScreenUpdates:NO];
    if (!shot || !window.windowScene) return;

    PMSWSwipe *sw = [PMSWSwipe new];
    sw.step = step;
    sw.next = [self postAt:step];
    sw.toProfile = self.fromElsewhere;
    sw.index = sw.next ? (step > 0 ? 0 : sw.next.mediaCount - 1) : 0;
    sw.key = sw.next ? PMSWKey(sw.next.statusID, sw.index) : nil;

    UIWindow *cover = [[UIWindow alloc] initWithWindowScene:window.windowScene];
    cover.frame = window.frame;
    cover.windowLevel = UIWindowLevelStatusBar + 1;
    cover.userInteractionEnabled = NO;
    cover.backgroundColor = UIColor.clearColor;
    UIViewController *holder = [UIViewController new];
    holder.view.backgroundColor = UIColor.clearColor;
    cover.rootViewController = holder;
    UIView *stage = holder.view;
    stage.frame = cover.bounds;
    shot.frame = stage.bounds;
    [stage addSubview:shot];
    sw.cover = cover;
    sw.stage = stage;
    sw.picture = shot;

    if (sw.next || sw.toProfile) {
        UIColor *back = viewer.view.backgroundColor;
        if (!back || CGColorGetAlpha(back.CGColor) < 1) back = UIColor.blackColor;
        CGFloat w = stage.bounds.size.width;
        UIView *page = [[UIView alloc] initWithFrame:stage.bounds];
        page.backgroundColor = back;
        UIImageView *photo = [[UIImageView alloc] init];
        photo.contentMode = UIViewContentModeScaleAspectFit;
        photo.clipsToBounds = YES;
        photo.image = sw.key ? self.images[sw.key] : nil;
        [page addSubview:photo];
        page.transform = CGAffineTransformMakeTranslation(step > 0 ? w : -w, 0);
        [stage addSubview:page];
        sw.page = page;
        sw.photo = photo;
        if (sw.next) [self lay:sw];
        else sw.waiting = PMSWWaiting(page, self.author);
    }
    cover.hidden = NO;
    self.swipe = sw;
}

- (void)drag:(CGFloat)dx {
    PMSWSwipe *sw = self.swipe;
    if (!sw || sw.letGo) return;
    CGFloat w = sw.stage.bounds.size.width;
    BOOL ahead = sw.step > 0 ? dx < 0 : dx > 0;
    CGFloat x = sw.page && ahead ? dx : PMSWRubber(dx, w);
    sw.offset = x;
    sw.picture.transform = CGAffineTransformMakeTranslation(x, 0);
    sw.page.transform = CGAffineTransformMakeTranslation(x + (sw.step > 0 ? w : -w), 0);
}

/// Past a third of the screen, or a flick that way: the page turns; otherwise it springs back.
- (void)letGo:(CGFloat)dx velocity:(CGFloat)vx cancelled:(BOOL)cancelled {
    PMSWSwipe *sw = self.swipe;
    if (!sw || sw.letGo) return;
    sw.letGo = YES;
    CGFloat w = sw.stage.bounds.size.width, way = sw.step > 0 ? -1 : 1;
    CGFloat along = dx * way, speed = vx * way;
    BOOL turn = !cancelled && sw.page && ((along > w * 0.3 && speed > -250) || (along > 24 && speed > 400));
    if (turn) {
        [self turn:sw speed:speed];
        return;
    }
    BOOL wantedMore = !cancelled && !sw.next && !sw.toProfile && sw.step > 0 && (along > 40 || speed > 400);
    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc] initWithDampingRatio:1.0];
    UIViewPropertyAnimator *back = [[UIViewPropertyAnimator alloc] initWithDuration:0.32 timingParameters:spring];
    [back addAnimations:^{
        sw.picture.transform = CGAffineTransformIdentity;
        sw.page.transform = CGAffineTransformMakeTranslation(sw.step > 0 ? w : -w, 0);
    }];
    __weak typeof(self) weakSelf = self;
    [back addCompletion:^(UIViewAnimatingPosition position) {
        sw.cover.hidden = YES;
        sw.cover = nil;
        if (weakSelf.swipe == sw) weakSelf.swipe = nil;
    }];
    [back startAnimation];
    if (wantedMore) {
        [self loadMore];
        PikoToast(PMSWText(@"piko_media_swipe_loading", @"Loading more posts…"));
    }
}

/// The page turns (carrying the finger's speed); under the cover, X's viewer opens the next post.
- (void)turn:(PMSWSwipe *)sw speed:(CGFloat)speed {
    self.moving = YES;
    sw.cover.userInteractionEnabled = YES;
    PMSWLog([NSString stringWithFormat:@"turn %+ld to post %lld (media %ld)", (long)sw.step, sw.next.statusID, (long)sw.index]);
    CGFloat w = sw.stage.bounds.size.width, way = sw.step > 0 ? -1 : 1;
    CGFloat left = MAX(1, w - fabs(sw.offset));
    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc] initWithDampingRatio:1.0
                                                                              initialVelocity:CGVectorMake(MIN(MAX(speed, 0) / left, 12), 0)];
    UIViewPropertyAnimator *slide = [[UIViewPropertyAnimator alloc] initWithDuration:0.3 timingParameters:spring];
    [slide addAnimations:^{
        sw.picture.transform = CGAffineTransformMakeTranslation(way * w, 0);
        sw.page.transform = CGAffineTransformIdentity;
    }];
    __weak typeof(self) weakSelf = self;
    [slide addCompletion:^(UIViewAnimatingPosition position) {
        sw.slid = YES;
        [weakSelf settle:sw];
    }];
    [slide startAnimation];
    [CATransaction flush];  // the slide runs on its own from here, whatever X does below

    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) s = weakSelf;
        if (!s) return;
        void (^openPost)(void) = ^{
            typeof(self) s2 = weakSelf;
            T1StatusPhotoVideoForwardView *media = s2 && sw.next ? [s2 find:sw.next] : nil;
            if (!media) {
                PMSWLog(@"next post not found");
                sw.failed = sw.ready = YES;
                [s2 settle:sw];
                return;
            }
            if (!sw.photo.image) {
                id image = [media respondsToSelector:@selector(imageAtIndex:)] ? [media imageAtIndex:sw.index] : nil;
                if ([image isKindOfClass:UIImage.class]) {
                    sw.photo.image = image;
                    [s2 place:sw];
                    sw.photo.alpha = 0;
                    [UIView animateWithDuration:0.15 animations:^{ sw.photo.alpha = 1; }];
                }
            }
            s2.onViewer = ^{
                sw.ready = YES;
                [weakSelf settle:sw];
            };
            UIViewController *old = PMSWTop(media.window);
            [s2 tap:media post:sw.next index:sw.index];
            [s2 follow:sw from:old last:CGRectNull tries:100];
        };
        void (^open)(void) = sw.toProfile ? ^{
            [weakSelf openProfileFor:sw then:openPost];
        } : openPost;
        if (s.viewer) [s close:s.viewer then:open];
        else open();
    });
    // Should X not open it, the cover still goes.
    double wait = sw.toProfile ? 8 : 3;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        sw.slid = sw.ready = YES;
        [weakSelf settle:sw];
    });
}

/// While the page slides in: as soon as X's viewer for the next post has laid its photo out, ours drifts there,
/// so it is in place before the cover goes. X first zooms its photo in from the post, so only a photo centred
/// across the screen and holding still counts.
- (void)follow:(PMSWSwipe *)sw from:(UIViewController *)old last:(CGRect)last tries:(int)tries {
    if (sw.done || tries <= 0 || !sw.photo.image || sw.video) return;
    UIViewController *top = PMSWTop(self.timeline.view.window);
    CGRect r = top && top != old ? PMSWLaidOutPhoto(top.view) : CGRectNull;
    CGFloat w = sw.stage.bounds.size.width;
    BOOL laidOut = !CGRectIsNull(r) && fabs(CGRectGetMidX(r) - w / 2) < 1.5 && (r.size.width > w - 1.5 || r.size.height > w);
    if (laidOut && CGRectEqualToRect(CGRectIntegral(r), CGRectIntegral(last))) {
        CGRect target = [sw.stage convertRect:r fromView:nil];  // the page lines up with the stage once slid
        if (fabs(CGRectGetMinY(target) - CGRectGetMinY(sw.photo.frame)) > 0.5 || fabs(target.size.width - sw.photo.frame.size.width) > 0.5) {
            PMSWLog([NSString stringWithFormat:@"follow: %@ -> %@%@", NSStringFromCGRect(sw.photo.frame), NSStringFromCGRect(target), sw.slid ? @" (after slide)" : @""]);
            [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{ sw.photo.frame = target; } completion:nil];
        }
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf follow:sw from:old last:laidOut ? r : CGRectNull tries:tries - 1];
    });
}

/// Once the page has turned and X's viewer is up: the photo settles where X shows it and the cover fades.
- (void)settle:(PMSWSwipe *)sw {
    if (sw.done || !sw.slid || !sw.ready) return;
    sw.done = YES;
    BOOL timedOut = self.onViewer != nil;
    if (self.swipe == sw) self.swipe = nil;
    self.moving = NO;
    self.onViewer = nil;
    CGRect target = CGRectNull;
    if (!sw.failed && sw.photo.image) {
        CGRect drawn = PMSWDrawnVideo(self.viewer.view);
        CGFloat sw0 = sw.stage.bounds.size.width;
        if (!CGRectIsNull(drawn) && fabs(CGRectGetMidX(drawn) - sw0 / 2) < 1.5 && drawn.size.width > sw0 - 1.5)
            target = [sw.stage convertRect:drawn fromView:nil];
        CGRect photo = CGRectIsNull(target) ? PMSWLaidOutPhoto(self.viewer.view) : CGRectNull;
        CGFloat w = sw.stage.bounds.size.width;
        if (!CGRectIsNull(photo) && fabs(CGRectGetMidX(photo) - w / 2) < 1.5) target = [sw.stage convertRect:photo fromView:nil];
    }
    // X still laying its photo out (far from where it settles): keep ours where it is.
    CGRect placed = sw.photo.frame;
    if (!CGRectIsNull(target) && fabs(CGRectGetMidY(target) - CGRectGetMidY(placed)) > placed.size.height / 2) target = CGRectNull;
#ifdef PIKO_DEV
    {
        // What X lays its media out around, for working out its rule.
        NSMutableString *info = [NSMutableString string];
        UIView *root = self.viewer.view;
        UIImageView *img = PMSWLargestImage(root);
        for (UIView *v = img.superview; v && v != root; v = v.superview)
            if ([v isKindOfClass:UIScrollView.class]) {
                UIScrollView *sv = (UIScrollView *)v;
                [info appendFormat:@" zoom %@ inset %@ adjusted %@ offset %@ content %@;", NSStringFromCGRect([sv convertRect:sv.bounds toView:nil]),
                                   NSStringFromUIEdgeInsets(sv.contentInset), NSStringFromUIEdgeInsets(sv.adjustedContentInset),
                                   NSStringFromCGPoint(sv.contentOffset), NSStringFromCGSize(sv.contentSize)];
                break;
            }
        if (img) [info appendFormat:@" imageView %@ image %@;", NSStringFromCGRect([img convertRect:img.bounds toView:nil]), NSStringFromCGSize(img.image.size)];
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
        while (stack.count) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            NSString *name = NSStringFromClass(v.class);
            if ([name hasSuffix:@"PluginView"] || [name hasSuffix:@"BottomBarControls"] || [name containsString:@"Author"])
                for (NSString *want in @[ [name componentsSeparatedByString:@"Swift"].lastObject ])
                    [info appendFormat:@" %@ %@ a=%.2f h=%d;", want, NSStringFromCGRect([v convertRect:v.bounds toView:nil]), v.alpha, v.hidden];
            [stack addObjectsFromArray:v.subviews];
        }
        NSString *text = [PMSWValue(sw.next.status, @"text") description];
        [info appendFormat:@" text %lu chars, %lu lines", (unsigned long)text.length,
                           (unsigned long)[text componentsSeparatedByString:@"\n"].count];
        PMSWLog([@"layout:" stringByAppendingString:info]);
    }
#endif
    PMSWLog([NSString stringWithFormat:@"settled on post %lld%@%@ (placed %@, X shows %@)", self.statusID, sw.failed ? @" (failed)" : @"",
                                       timedOut ? @" (timed out)" : @"", NSStringFromCGRect(placed), NSStringFromCGRect(target)]);
    UIWindow *cover = sw.cover;
    sw.cover = nil;
    cover.userInteractionEnabled = NO;  // the next swipe can start while it fades
    [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        if (!CGRectIsNull(target)) sw.photo.frame = [sw.photo.superview convertRect:target fromView:sw.stage];
        sw.stage.alpha = 0;
    } completion:^(BOOL finished) {
        cover.hidden = YES;  // the block holds the window until here
    }];
#ifdef PIKO_DEV
    [self checkLoaded:sw.next.statusID video:sw.video at:CFAbsoluteTimeGetCurrent() wait:1];
#endif
}

#ifdef PIKO_DEV
/// Logs whether X's viewer has the post's photo or video on screen yet (1, 3 and 6 s after the swipe).
- (void)checkLoaded:(long long)statusID video:(BOOL)video at:(CFAbsoluteTime)start wait:(double)wait {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) s = weakSelf;
        if (!s || s.statusID != statusID || s.swipe || !s.viewer.view.window) return;  // swiped on or closed
        UIView *root = s.viewer.view;
        BOOL shown = video ? !CGRectIsNull(PMSWDrawnVideo(root)) : PMSWLargestImage(root).image != nil;
        NSString *player = @"";
        if (video) {
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
            while (stack.count) {
                UIView *v = stack.lastObject;
                [stack removeLastObject];
                if ([v.layer isKindOfClass:AVPlayerLayer.class]) {
                    AVPlayerLayer *l = (AVPlayerLayer *)v.layer;
                    AVPlayerItem *item = l.player.currentItem;
                    player = [NSString stringWithFormat:@" (player: rate %.1f, item status %ld, ready %d, buffered %.1fs%@)", l.player.rate,
                                                        (long)item.status, l.readyForDisplay, CMTimeGetSeconds(CMTimeRangeGetEnd(item.loadedTimeRanges.lastObject.CMTimeRangeValue)),
                                                        item.error ? [@", error " stringByAppendingString:item.error.localizedDescription] : @""];
                    break;
                }
                [stack addObjectsFromArray:v.subviews];
            }
            if (!player.length) player = @" (no player yet)";
        }
        PMSWLog([NSString stringWithFormat:@"post %lld after %.1fs: %@%@", statusID, CFAbsoluteTimeGetCurrent() - start,
                                           shown ? @"showing" : @"NOT showing yet", player]);
        if (!shown && wait < 3) [s checkLoaded:statusID video:video at:start wait:wait < 2 ? 2 : 3];
    });
}
#endif

#pragma mark To the poster's profile

/// Opens the poster's profile (without animation, under the cover), waits for its posts, and picks the post to
/// open there: the one after the post the viewer showed, or the profile's first post with media.
- (void)openProfileFor:(PMSWSwipe *)sw then:(void (^)(void))then {
    UINavigationController *nav = self.timeline.navigationController;
    Class factory = objc_getClass("T1ProfileViewControllerFactory");
    SEL make = NSSelectorFromString(@"profileViewControllerForUser:account:sourceNavigationMetadata:");
    UIViewController *profile = nil;
    @try {
        if (nav && self.author && self.account && [factory respondsToSelector:make])
            profile = ((id (*)(id, SEL, id, id, id))objc_msgSend)(factory, make, self.author, self.account, nil);
    } @catch (NSException *e) {
        PMSWLog([@"profile failed: " stringByAppendingString:e.reason ?: e.name]);
    }
    if (![profile isKindOfClass:UIViewController.class]) {
        PMSWLog(@"no profile to open");
        then();  // no post: the cover goes
        return;
    }
    PMSWLog([NSString stringWithFormat:@"opening profile of %lld", self.owner]);
    [nav pushViewController:profile animated:NO];
    [self waitForPosts:sw profile:profile then:then last:-1 tries:80];
}

/// The posts timeline a profile shows, once it has loaded some posts with media.
static UIViewController *PMSWProfileTimeline(UIViewController *vc, long long owner) {
    Class timelineClass = objc_getClass("TFNItemsDataViewController");
    if (timelineClass && [vc isKindOfClass:timelineClass] && vc.isViewLoaded && vc.view.window && PMSWPosts(vc, owner).count) return vc;
    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *found = PMSWProfileTimeline(c, owner);
        if (found) return found;
    }
    return nil;
}

- (void)waitForPosts:(PMSWSwipe *)sw profile:(UIViewController *)profile then:(void (^)(void))then last:(NSInteger)last tries:(int)tries {
    if (sw.done) return;
    UIViewController *timeline = PMSWProfileTimeline(profile, self.owner);
    NSArray<PMSWPost *> *posts = timeline ? PMSWPosts(timeline, self.owner) : nil;
    BOOL reposts = [PikoDefaults() boolForKey:PMSWRepostsKey];
    NSMutableArray<PMSWPost *> *list = [NSMutableArray array];
    for (PMSWPost *p in posts)
        if (reposts || !p.fromOthers || p.statusID == self.statusID) [list addObject:p];
    NSInteger at = -1;
    for (NSUInteger i = 0; i < list.count; i++)
        if (list[i].statusID == self.statusID) at = (NSInteger)i;
    // Settled: the post is there, or what has loaded holds still (the first page is in).
    BOOL settled = list.count && (at >= 0 || (NSInteger)list.count == last);
    if (!settled && tries > 1) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf waitForPosts:sw profile:profile then:then last:(NSInteger)list.count tries:tries - 1];
        });
        return;
    }
    PMSWPost *next = nil;
    if (list.count) {
        NSInteger target = at >= 0 ? at + sw.step : 0;
        next = list[target >= 0 && target < (NSInteger)list.count ? target : MAX(at, 0)];
    }
    PMSWLog([NSString stringWithFormat:@"profile has %lu posts with media (post on screen %@): opening %lld", (unsigned long)list.count,
                                       at >= 0 ? @"found" : @"not found", next.statusID]);
    if (next) {
        // From here on it is the profile's swipe.
        self.timeline = timeline;
        self.fromElsewhere = NO;
        self.outside = NO;
        sw.next = next;
        sw.index = sw.step > 0 || at < 0 ? 0 : next.mediaCount - 1;
        sw.key = PMSWKey(next.statusID, sw.index);
        [sw.waiting removeFromSuperview];
        sw.photo.image = self.images[sw.key];
        [self lay:sw];
    }
    then();
}

/// Closes X's viewer at once, as its close button does (presented or pushed).
- (void)close:(UIViewController *)viewer then:(void (^)(void))then {
    for (UIViewController *a = viewer; a; a = a.parentViewController) {
        UINavigationController *nav = a.navigationController;
        if (nav && a.parentViewController == nav) {
            NSUInteger i = [nav.viewControllers indexOfObjectIdenticalTo:a];
            if (i != NSNotFound && i > 0) {
                PMSWLog([@"close: pop " stringByAppendingString:NSStringFromClass(a.class)]);
                [nav popToViewController:nav.viewControllers[i - 1] animated:NO];
                dispatch_async(dispatch_get_main_queue(), then);
                return;
            }
        }
        if (!a.parentViewController && a.presentingViewController) {
            PMSWLog([@"close: dismiss " stringByAppendingString:NSStringFromClass(a.class)]);
            [a.presentingViewController dismissViewControllerAnimated:NO completion:^{
                dispatch_async(dispatch_get_main_queue(), then);
            }];
            return;
        }
    }
    then();
}

/// Shows a post in the profile's timeline and finds its media there.
- (T1StatusPhotoVideoForwardView *)find:(PMSWPost *)post {
    UIScrollView *list = PMSWValue(self.timeline, @"dataViewIfLoaded");
    if (!list) return nil;
    NSIndexPath *path = post.path;
    UIView *cell = nil;
    @try {
        if ([list isKindOfClass:UITableView.class]) {
            UITableView *t = (UITableView *)list;
            if (path.section >= t.numberOfSections || path.row >= [t numberOfRowsInSection:path.section]) return nil;
            [t scrollToRowAtIndexPath:path atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
            [t layoutIfNeeded];
            cell = [t cellForRowAtIndexPath:path];
        } else if ([list isKindOfClass:UICollectionView.class]) {
            UICollectionView *c = (UICollectionView *)list;
            NSIndexPath *item = [NSIndexPath indexPathForItem:path.row inSection:path.section];
            if (item.section >= c.numberOfSections || item.item >= [c numberOfItemsInSection:item.section]) return nil;
            [c scrollToItemAtIndexPath:item atScrollPosition:UICollectionViewScrollPositionCenteredVertically animated:NO];
            [c layoutIfNeeded];
            cell = [c cellForItemAtIndexPath:item];
        }
    } @catch (NSException *e) {
        PMSWLog([@"scroll failed: " stringByAppendingString:e.reason ?: e.name]);
        return nil;
    }
    if (!cell) return nil;

    Class media = objc_getClass("T1StatusPhotoVideoForwardView");
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:cell];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:media] && [PMSWValue(PMSWShown(PMSWStatus(((T1StatusPhotoVideoForwardView *)v).viewModel)), @"statusID") longLongValue] == post.statusID)
            return (T1StatusPhotoVideoForwardView *)v;
        [stack addObjectsFromArray:v.subviews];
    }
    return nil;
}

/// Outside a profile: sets the swipe up as media_swipe_elsewhere says, for the post on screen.
- (void)applyMode {
    if (!self.outside) return;
    NSString *mode = [PikoDefaults() stringForKey:PMSWElsewhereKey];
    UIViewController *feed = self.feed;
    self.timeline = feed;
    self.off = YES;
    self.fromElsewhere = NO;
    self.owner = 0;
    if ([mode isEqualToString:@"timeline"]) {
        for (PMSWPost *p in PMSWPosts(feed, 0))
            if (p.statusID == self.statusID) self.off = NO;  // listed in the feed
    } else if ([mode isEqualToString:@"poster"]) {
        self.author = PMSWValue(self.shown, @"fromUser");
        self.owner = [PMSWValue(self.shown, @"fromUserID") longLongValue];
        self.fromElsewhere = YES;
        self.off = !self.author || !self.account || self.owner <= 0;
    }
    PMSWLog([NSString stringWithFormat:@"outside a profile, post %lld: %@%@", self.statusID, mode, self.off ? @" (X's swipe)" : @""]);
    if (!self.off && self.viewer) [self prefetch];
}

/// Taps a post's media, as a person would: X opens its viewer.
- (void)tap:(T1StatusPhotoVideoForwardView *)media post:(PMSWPost *)post index:(NSInteger)index {
    self.statusID = post.statusID;
    self.shown = post.status;
    self.mediaCount = post.mediaCount;
    gPMSWReplaying = YES;
    @try {
        [media _t1_mediaTapActionAtIndex:(unsigned long long)MAX(0, MIN(index, post.mediaCount - 1))];
    } @catch (NSException *e) {
        PMSWLog([@"tap failed: " stringByAppendingString:e.reason ?: e.name]);
    } @finally {
        gPMSWReplaying = NO;
    }
}

@end

#pragma mark - Opening

/// After a tap on profile media: once X's viewer is up, it gets the left/right swipe.
static void PMSWWatchForViewer(PMSWSession *session, UIWindow *window, UIViewController *before, int tries) {
    if (session != gPMSWSession || tries <= 0 || !window) return;
    UIViewController *top = PMSWTop(window);
    if (top && top != before && !top.isBeingPresented && !top.transitionCoordinator) {
        [session attachTo:top];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        PMSWWatchForViewer(session, window, before, tries - 1);
    });
}

/// The signed-in account a view's screen belongs to.
static id PMSWAccount(UIResponder *r) {
    for (; r; r = r.nextResponder) {
        id account = PMSWValue(r, @"account");
        if ([NSStringFromClass([account class]) containsString:@"Account"]) return account;
    }
    return nil;
}

/// A tap on media in a post: the session that follows X's viewer, on a profile or (as the setting says) anywhere
/// else; nil when it's off there.
static PMSWSession *PMSWSessionFor(T1StatusPhotoVideoForwardView *view, NSInteger index) {
    if (![PikoDefaults() boolForKey:PMSWEnabledKey] || PMSWFlag(view, @"isShowingAd", NO)) return nil;
    Class timelineClass = objc_getClass("TFNItemsDataViewController");
    UIViewController *timeline = timelineClass ? PMSWController(view, timelineClass) : nil;
    UIViewController *profile = timeline ? PMSWProfile(timeline) : nil;
    id shown = PMSWShown(PMSWStatus(view.viewModel));
    long long sid = [PMSWValue(shown, @"statusID") longLongValue];
    if (sid <= 0 || !timeline) return nil;
    if (!profile) {
        PMSWSession *s = [PMSWSession new];
        s.outside = YES;
        s.feed = timeline;
        s.statusID = sid;
        s.shown = shown;
        s.mediaCount = PMSWMediaCount(shown);
        s.account = PMSWAccount(view);
        PMSWLog([NSString stringWithFormat:@"tap on post %lld in %@", sid, NSStringFromClass(timeline.class)]);
        if (s.mediaCount <= 0) return nil;
        [s applyMode];
        return s;
    }
    long long owner = [PMSWValue(PMSWValue(profile, @"profileViewControllerUserContext"), @"userID") longLongValue];
    PMSWPost *post = nil;
    for (PMSWPost *p in PMSWPosts(timeline, owner))
        if (p.statusID == sid) post = p;
    PMSWLog([NSString stringWithFormat:@"tap on post %lld in %@ (profile %lld): %@", sid, NSStringFromClass(timeline.class), owner, post ? @"listed" : @"not listed"]);
    if (!post) return nil;
    PMSWSession *s = [PMSWSession new];
    s.timeline = timeline;
    s.owner = owner;
    s.statusID = sid;
    s.mediaCount = post.mediaCount;
    return s;
}

%hook T1StatusPhotoVideoForwardView
// Every tap on a post's photos and videos ends here (_t1_imageTapAction and inlineMediaViewWasTapped:withEvent:
// call it with index 0), before X's delegate opens its viewer. X opens it as always; the session only follows.
- (void)_t1_mediaTapActionAtIndex:(unsigned long long)index {
    PMSWSession *session = gPMSWReplaying ? gPMSWSession : nil;
    if (!gPMSWReplaying) {
        @try {
            session = PMSWSessionFor((T1StatusPhotoVideoForwardView *)self, (NSInteger)index);
        } @catch (NSException *e) {
            PMSWLog([@"failed: " stringByAppendingString:e.reason ?: e.name]);
            session = nil;
        }
        gPMSWSession = session;
    }
    UIWindow *window = ((UIView *)self).window;
    UIViewController *before = session && window ? PMSWTop(window) : nil;
    %orig;
    if (session && window) PMSWWatchForViewer(session, window, before, 60);
}
%end

#pragma mark The viewer's "…" menu

/// X's "…" sheet (TFNMenuSheetViewController) about to be made for the viewer: the swipe's two settings to add at
/// its end (the same settings as in Piko's settings), or nil to keep X's.
static NSArray *PMSWSheetItems(void) {
    PMSWSession *s = gPMSWSession;
    UIWindow *window = s.viewer.view.window;
    Class item = objc_getClass("TFNMenuSheetActionItem");
    if (!window || !item || PMSWTop(window) != s.viewer) return nil;
    double age = CFAbsoluteTimeGetCurrent() - s.touchTime;
    BOOL topRight = s.touchAt.y < window.safeAreaInsets.top + 90 && s.touchAt.x > window.bounds.size.width * 0.5;
    PMSWLog([NSString stringWithFormat:@"menu sheet over the viewer (last touch %@ %.1fs ago)", NSStringFromCGPoint(s.touchAt), age]);
    if (age < 3 && !topRight) return nil;  // another button's sheet
    s.touchTime = 0;
    s.touchAt = CGPointMake(-1, 1e6);  // once per tap: X may make the sheet in steps
    NSMutableArray *out = [NSMutableArray array];
    SEL header = NSSelectorFromString(@"sectionHeaderWithTitle:");
    SEL toggle = NSSelectorFromString(@"switchWithTitle:subtitle:imageName:initialState:switchToggleAction:");
    SEL pick = NSSelectorFromString(@"singleSelectCheckmarkWithTitle:subtitle:imageName:selected:action:");
    if ([item respondsToSelector:header]) [out addObject:((id (*)(id, SEL, id))objc_msgSend)(item, header, @"Media gallery")];
    if ([item respondsToSelector:toggle]) {
        BOOL on = [PikoDefaults() boolForKey:PMSWRepostsKey];
        void (^flip)(void) = ^{
            BOOL now = ![PikoDefaults() boolForKey:PMSWRepostsKey];
            [PikoDefaults() setBool:now forKey:PMSWRepostsKey];
            PMSWLog([NSString stringWithFormat:@"reposts & quotes: %@", now ? @"on" : @"off"]);
            [gPMSWSession prefetch];
        };
        [out addObject:((id (*)(id, SEL, id, id, id, BOOL, id))objc_msgSend)(item, toggle, @"Include reposts & quotes", nil, nil, on, flip)];
    }
    if (s.outside && [item respondsToSelector:pick]) {
        if ([item respondsToSelector:header]) [out addObject:((id (*)(id, SEL, id))objc_msgSend)(item, header, @"In feeds & search")];
        NSString *mode = [PikoDefaults() stringForKey:PMSWElsewhereKey];
        for (NSArray<NSString *> *o in PMSWElsewhereOptions()) {
            NSString *value = o[0], *label = o[1];
            void (^choose)(void) = ^{
                [PikoDefaults() setObject:value forKey:PMSWElsewhereKey];
                [gPMSWSession applyMode];
            };
            [out addObject:((id (*)(id, SEL, id, id, id, BOOL, id))objc_msgSend)(item, pick, label, nil, nil, [mode isEqualToString:value], choose)];
        }
    }
    PMSWLog([NSString stringWithFormat:@"menu sheet: + %lu entries", (unsigned long)out.count]);
    return out.count ? out : nil;
}

%hook TFNMenuSheetViewController
- (id)initWithActionItems:(NSArray *)items {
    NSArray *mine = PMSWSheetItems();
    return %orig(mine ? [items ?: @[] arrayByAddingObjectsFromArray:mine] : items);
}
- (id)initWithTitle:(NSString *)title actionItems:(NSArray *)items {
    NSArray *mine = PMSWSheetItems();
    return %orig(title, mine ? [items ?: @[] arrayByAddingObjectsFromArray:mine] : items);
}
- (id)initWithMessage:(id)message actionItems:(NSArray *)items {
    NSArray *mine = PMSWSheetItems();
    return %orig(message, mine ? [items ?: @[] arrayByAddingObjectsFromArray:mine] : items);
}
- (id)initWithTitle:(NSString *)title titleStyle:(long long)style actionItems:(NSArray *)items {
    NSArray *mine = PMSWSheetItems();
    return %orig(title, style, mine ? [items ?: @[] arrayByAddingObjectsFromArray:mine] : items);
}
- (id)initWithTitle:(NSString *)title message:(id)message actionItemSections:(NSArray *)sections {
    NSArray *mine = PMSWSheetItems();
    return %orig(title, message, mine ? [sections ?: @[] arrayByAddingObject:mine] : sections);
}
- (id)initWithTitle:(NSString *)title message:(id)message messageIconName:(NSString *)icon actionItemSections:(NSArray *)sections {
    NSArray *mine = PMSWSheetItems();
    return %orig(title, message, icon, mine ? [sections ?: @[] arrayByAddingObject:mine] : sections);
}
%end

%ctor {
    [PikoDefaults() registerDefaults:@{PMSWEnabledKey : @YES, PMSWElsewhereKey : @"x", PMSWRepostsKey : @NO}];
}
