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
// "Include reposts" (media_swipe_include_reposts) adds the account's reposts and the posts it quotes.
//
// Nothing is kept but the post on screen: the order is read from the timeline at each swipe.
#import <UIKit/UIKit.h>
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
            id shown = PMSWShown(PMSWStatus(items[i]));
            if (!shown) continue;
            NSIndexPath *path = [NSIndexPath indexPathForRow:(NSInteger)i inSection:(NSInteger)s];
            long long author = [PMSWValue(shown, @"fromUserID") longLongValue];
            PMSWAdd(shown, owner > 0 && author != owner, path, out, seen);
            id quoted = PMSWValue(shown, @"quotedStatus");
            if (quoted) PMSWAdd(quoted, owner > 0 && [PMSWValue(quoted, @"fromUserID") longLongValue] != owner, path, out, seen);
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
// How X's viewer places a photo, and a video (apart: it lays them out differently): fitted into its media view
// (in the window), with the space left over split `align` above, the rest below (X keeps media high, clear of
// the post's text). Learnt from what X shows.
@property (nonatomic) CGRect photoFrame, videoFrame;
@property (nonatomic) CGFloat photoAlign, videoAlign;
@property (nonatomic) BOOL showingVideo;  // the viewer opened on a video or GIF
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *images;  // the neighbours' photos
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

/// X's media view in its viewer (photo or video), the largest one on screen.
static UIView *PMSWMediaView(UIView *root) {
    Class cls = objc_getClass("T1ImmersivePlayerView");
    if (!cls || !root.window) return nil;
    UIView *best = nil;
    CGFloat bestArea = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (v.hidden || v.alpha < 0.01) continue;
        if ([v isKindOfClass:cls]) {
            CGRect seen = CGRectIntersection([v convertRect:v.bounds toView:nil], v.window.bounds);
            CGFloat area = CGRectIsNull(seen) ? 0 : seen.size.width * seen.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = v;
            }
            continue;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return best;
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

/// Where X's viewer fits a photo (the zoom area around its photo), in `into`'s coordinates.
static CGRect PMSWPhotoArea(UIView *root, UIView *into) {
    UIView *photo = PMSWLargestImage(root);
    UIView *area = photo;
    for (UIView *v = photo.superview; v && v != root; v = v.superview)
        if ([v isKindOfClass:UIScrollView.class]) {
            area = v;
            break;
        }
    if (area) return [into convertRect:area.bounds fromView:area];
    return UIEdgeInsetsInsetRect(into.bounds, into.window.safeAreaInsets);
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
@property (nonatomic) CGRect area;  // where X fits photos
@property (nonatomic) BOOL video;  // the next post's media is a video or GIF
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
    [self learnPhotoPlace:6];
#ifdef PIKO_DEV
    static BOOL dumped;
    if (!dumped) {
        dumped = YES;
        UIView *root = viewer.view;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSMutableString *out = [NSMutableString stringWithString:@"viewer layout:\n"];
            NSMutableArray *stack = [NSMutableArray arrayWithObject:@[ root, @0 ]];
            int lines = 0;
            while (stack.count && lines < 160) {
                NSArray *e = stack.lastObject;
                [stack removeLastObject];
                UIView *v = e[0];
                int depth = [e[1] intValue];
                CGRect r = [v convertRect:v.bounds toView:nil];
                if (v.hidden || r.size.width < 60 || r.size.height < 60) continue;
                NSString *extra = @"";
                if ([v isKindOfClass:UIImageView.class])
                    extra = [NSString stringWithFormat:@" image=%@ mode=%ld", ((UIImageView *)v).image ? NSStringFromCGSize(((UIImageView *)v).image.size) : @"nil", (long)v.contentMode];
                if (v.layer.contents) extra = [extra stringByAppendingString:@" layer-contents"];
                for (CALayer *l in v.layer.sublayers)
                    if (![l.delegate isKindOfClass:UIView.class]) extra = [extra stringByAppendingFormat:@" +%@%@", NSStringFromClass(l.class), NSStringFromCGRect(l.frame)];
                [out appendFormat:@"%@%@ %@ a=%.2f%@\n", [@"" stringByPaddingToLength:MIN(depth, 30) withString:@" " startingAtIndex:0],
                                  NSStringFromClass(v.class), NSStringFromCGRect(r), v.alpha, extra];
                lines++;
                for (UIView *sub in v.subviews.reverseObjectEnumerator) [stack addObject:@[ sub, @(depth + 1) ]];
            }
            PMSWLog(out);
        });
    }
#endif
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
}

/// Notes where X's viewer centres its photo, so the next post's photo comes in at the same place.
- (void)learnPhotoPlace:(int)tries {
    UIView *root = self.viewer.view;
    UIView *media = PMSWMediaView(root);
    CGRect drawn = PMSWDrawnVideo(media ?: root);
    BOOL video = !CGRectIsNull(drawn);
    if (self.showingVideo && !video) {
        // The video is not drawing yet (its still is shown meanwhile, placed otherwise): look again shortly.
        UIViewController *viewer = self.viewer;
        PMSWLog(@"place: video not drawing yet");
        if (tries > 1 && viewer)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.viewer == viewer && self.showingVideo) [self learnPhotoPlace:tries - 1];
            });
        return;
    }
    UIImageView *photo = video ? nil : (PMSWLargestImage(media ?: root) ?: PMSWLargestImage(root));
    if (photo) drawn = PMSWDrawnRect(photo, nil);
    if (CGRectIsNull(drawn) || drawn.size.height < 40) {
        // X may still be loading the photo: look again shortly.
        UIViewController *viewer = self.viewer;
        PMSWLog([NSString stringWithFormat:@"place: nothing drawn yet (media view %@)", media ? @"found" : @"missing"]);
        if (tries > 1 && viewer)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.viewer == viewer) [self learnPhotoPlace:tries - 1];
            });
        return;
    }
    // Without X's media view (another X version): the zoom area around the photo.
    CGRect frame = media ? [media convertRect:media.bounds toView:nil] : (photo ? PMSWPhotoArea(root, root.window) : CGRectNull);
    if (CGRectIsNull(frame) || frame.size.height < 100) {
        PMSWLog([NSString stringWithFormat:@"place: no frame (media view %@, drawn %@)", media ? @"found" : @"missing", NSStringFromCGRect(drawn)]);
        return;
    }
    CGFloat spare = frame.size.height - drawn.size.height;
    CGFloat align = spare > 24 ? MIN(MAX((CGRectGetMinY(drawn) - CGRectGetMinY(frame)) / spare, 0), 1) : -1;
    if (video) {
        self.videoFrame = frame;
        if (align >= 0) self.videoAlign = align;
    } else {
        self.photoFrame = frame;
        if (align >= 0) self.photoAlign = align;
    }
    PMSWLog([NSString stringWithFormat:@"%@ place: media %@, drawn %@, align %.2f", video ? @"video" : @"photo",
                                       NSStringFromCGRect(frame), NSStringFromCGRect(drawn), align]);
}

/// The next post's photo (a video's still), placed as X places that kind; what is not learnt yet comes from
/// the other kind.
- (void)place:(PMSWSwipe *)sw {
    CGSize size = sw.photo.image.size;
    CGRect frame = sw.video ? self.videoFrame : self.photoFrame;
    if (CGRectIsEmpty(frame)) frame = sw.video ? self.photoFrame : self.videoFrame;
    CGFloat align = sw.video ? self.videoAlign : self.photoAlign;
    if (align <= 0) align = sw.video ? self.photoAlign : self.videoAlign;
    BOOL learnt = !CGRectIsEmpty(frame);
    CGRect area = learnt ? [sw.stage convertRect:frame fromView:nil] : sw.area;
    if (size.width <= 0 || size.height <= 0 || CGRectIsEmpty(area)) {
        sw.photo.frame = area;
        return;
    }
    CGFloat k = MIN(area.size.width / size.width, area.size.height / size.height);
    CGSize fit = CGSizeMake(size.width * k, size.height * k);
    if (!learnt || align <= 0) align = 0.5;
    CGFloat top = CGRectGetMinY(area) + (area.size.height - fit.height) * align;
    sw.photo.frame = CGRectMake(CGRectGetMidX(area) - fit.width / 2, top, fit.width, fit.height);
}

#pragma mark Posts around

/// The post `step` posts away from the one on screen (nil: none loaded), asking for more near the end.
- (PMSWPost *)postAt:(NSInteger)step {
    UIViewController *timeline = self.timeline;
    if (!timeline) return nil;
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
    if (self.moving || self.swipe || !self.timeline || !self.viewer || ![self onOpenedPost]) return NO;
    CGPoint t = [self.pan translationInView:g.view], v = [self.pan velocityInView:g.view];
    CGFloat x = t.x + v.x * 0.03, y = t.y + v.y * 0.03;
    if (fabs(x) <= fabs(y) || x == 0) return NO;
    if (PMSWZoomed(g.view)) return NO;
    NSInteger at = [self mediaIndex];
    if (x < 0) return at >= 0 ? at >= self.mediaCount - 1 : self.mediaCount <= 1;
    return at >= 0 ? at <= 0 : self.mediaCount <= 1;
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
    sw.index = sw.next ? (step > 0 ? 0 : sw.next.mediaCount - 1) : 0;
    sw.key = sw.next ? PMSWKey(sw.next.statusID, sw.index) : nil;
    sw.video = sw.next && PMSWIsVideo(sw.next.status, sw.index);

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

    if (sw.next) {
        UIColor *back = viewer.view.backgroundColor;
        if (!back || CGColorGetAlpha(back.CGColor) < 1) back = UIColor.blackColor;
        CGFloat w = stage.bounds.size.width;
        UIView *page = [[UIView alloc] initWithFrame:stage.bounds];
        page.backgroundColor = back;
        UIImageView *photo = [[UIImageView alloc] init];
        photo.contentMode = UIViewContentModeScaleAspectFit;
        photo.clipsToBounds = YES;
        photo.image = self.images[sw.key];
        [page addSubview:photo];
        sw.area = PMSWPhotoArea(viewer.view, stage);
        page.transform = CGAffineTransformMakeTranslation(step > 0 ? w : -w, 0);
        [stage addSubview:page];
        sw.page = page;
        sw.photo = photo;
        [self place:sw];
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
    BOOL wantedMore = !cancelled && !sw.next && sw.step > 0 && (along > 40 || speed > 400);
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
    UIViewPropertyAnimator *slide = [[UIViewPropertyAnimator alloc] initWithDuration:0.36 timingParameters:spring];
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
        void (^open)(void) = ^{
            typeof(self) s2 = weakSelf;
            T1StatusPhotoVideoForwardView *media = s2 ? [s2 find:sw.next] : nil;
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
                }
            }
            s2.onViewer = ^{
                sw.ready = YES;
                [weakSelf settle:sw];
            };
            [s2 tap:media post:sw.next index:sw.index];
        };
        if (s.viewer) [s close:s.viewer then:open];
        else open();
    });
    // Should X not open it, the cover still goes.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        sw.slid = sw.ready = YES;
        [weakSelf settle:sw];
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
        if (!CGRectIsNull(drawn)) target = [sw.stage convertRect:drawn fromView:nil];
        UIImageView *shown = CGRectIsNull(target) ? PMSWLargestImage(self.viewer.view) : nil;
        if (shown) target = PMSWDrawnRect(shown, sw.stage);
    }
    PMSWLog([NSString stringWithFormat:@"settled on post %lld%@%@", self.statusID, sw.failed ? @" (failed)" : @"",
                                       timedOut ? @" (timed out)" : @""]);
    UIWindow *cover = sw.cover;
    sw.cover = nil;
    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        if (!CGRectIsNull(target)) sw.photo.frame = [sw.photo.superview convertRect:target fromView:sw.stage];
        sw.stage.alpha = 0;
    } completion:^(BOOL finished) {
        cover.hidden = YES;  // the block holds the window until here
    }];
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

/// Taps a post's media, as a person would: X opens its viewer.
- (void)tap:(T1StatusPhotoVideoForwardView *)media post:(PMSWPost *)post index:(NSInteger)index {
    self.statusID = post.statusID;
    self.mediaCount = post.mediaCount;
    self.showingVideo = PMSWIsVideo(post.status, index);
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
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        PMSWWatchForViewer(session, window, before, tries - 1);
    });
}

/// A tap on media in a post: on a profile, the session that follows X's viewer (nil elsewhere).
static PMSWSession *PMSWSessionFor(T1StatusPhotoVideoForwardView *view, NSInteger index) {
    if (PMSWFlag(view, @"isShowingAd", NO)) return nil;
    Class timelineClass = objc_getClass("TFNItemsDataViewController");
    UIViewController *timeline = timelineClass ? PMSWController(view, timelineClass) : nil;
    UIViewController *profile = timeline ? PMSWProfile(timeline) : nil;
    if (!profile) return nil;
    id shown = PMSWShown(PMSWStatus(view.viewModel));
    long long sid = [PMSWValue(shown, @"statusID") longLongValue];
    if (sid <= 0) return nil;
    long long owner = [PMSWValue(PMSWValue(profile, @"profileViewControllerUserContext"), @"userID") longLongValue];
    PMSWPost *post = nil;
    for (PMSWPost *p in PMSWPosts(timeline, owner))
        if (p.statusID == sid) post = p;
    PMSWLog([NSString stringWithFormat:@"tap on post %lld in %@ (owner %lld): %@", sid, NSStringFromClass(timeline.class), owner, post ? @"listed" : @"not listed"]);
    if (!post) return nil;
    PMSWSession *s = [PMSWSession new];
    s.timeline = timeline;
    s.owner = owner;
    s.statusID = sid;
    s.mediaCount = post.mediaCount;
    s.showingVideo = PMSWIsVideo(post.status, index);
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
    if (session && window) PMSWWatchForViewer(session, window, before, 20);
}
%end
