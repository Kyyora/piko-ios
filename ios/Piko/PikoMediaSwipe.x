// Profile media swipe: in X's own media viewer opened from a post on someone's profile, swiping left past the
// post's last photo or video opens the next post with media (right, past the first: the previous one), post
// after post, as X's gallery used to. Everything else is X's viewer as it is (reply, like, repost, bookmark,
// sound, its own swipes between a post's photos).
//
// The next post is opened as a tap on it does: the viewer closes, the profile's timeline shows that post and
// its media is tapped (X's own path), while a picture of the viewer slides away as a page turn. Near the end of
// what the timeline has loaded, it asks for the next page (by scrolling it to its bottom, as a person would).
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

static NSInteger PMSWMediaCount(id status) {
    NSArray *media = PMSWValue(PMSWValue(status, @"entities"), @"media");
    if (![media isKindOfClass:NSArray.class] || !media.count) media = PMSWValue(status, @"representedMediaEntities");
    return [media isKindOfClass:NSArray.class] ? (NSInteger)media.count : 0;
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
    if (self.pan.view == viewer.view) return;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
    pan.delegate = self;
    pan.cancelsTouchesInView = NO;
    pan.delaysTouchesBegan = NO;
    [viewer.view addGestureRecognizer:pan];
    self.pan = pan;
    PMSWLog([NSString stringWithFormat:@"attached to %@ (post %lld, %ld media)", NSStringFromClass(viewer.class), self.statusID, (long)self.mediaCount]);
}

/// Left or right only at the post's ends, so X's own swipes between its photos stay as they are.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (g != self.pan || self.moving || !self.timeline || ![self onOpenedPost]) return NO;
    CGPoint v = [self.pan velocityInView:g.view];
    if (fabs(v.x) < fabs(v.y) * 1.5) return NO;
    NSInteger at = [self mediaIndex];
    if (v.x < 0) return at >= 0 ? at >= self.mediaCount - 1 : self.mediaCount <= 1;
    return at >= 0 ? at <= 0 : self.mediaCount <= 1;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)panned:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;
    CGFloat dx = [g translationInView:g.view].x, vx = [g velocityInView:g.view].x;
    if (fabs(dx) < 70 && fabs(vx) < 650) return;
    [self move:dx < 0 ? 1 : -1];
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

- (void)move:(NSInteger)step {
    UIViewController *timeline = self.timeline, *viewer = self.viewer;
    if (!timeline || !viewer || self.moving) return;
    BOOL reposts = [PikoDefaults() boolForKey:PMSWRepostsKey];
    NSMutableArray<PMSWPost *> *posts = [NSMutableArray array];
    for (PMSWPost *p in PMSWPosts(timeline, self.owner))
        if (reposts || !p.fromOthers || p.statusID == self.statusID) [posts addObject:p];
    NSUInteger at = NSNotFound;
    for (NSUInteger i = 0; i < posts.count; i++)
        if (posts[i].statusID == self.statusID) at = i;
    if (at == NSNotFound) return;
    NSInteger target = (NSInteger)at + step;
    if (step > 0 && target + 3 >= (NSInteger)posts.count) [self loadMore];
    if (target < 0) return;
    if (target >= (NSInteger)posts.count) {
        PikoToast(PMSWText(@"piko_media_swipe_loading", @"Loading more posts…"));
        return;
    }
    PMSWPost *next = posts[target];
    self.moving = YES;

    // A picture of the viewer, above everything, slides away once X shows the next post under it.
    UIWindow *window = viewer.view.window;
    UIView *picture = [window snapshotViewAfterScreenUpdates:NO];
    UIWindow *cover = nil;
    if (picture && window.windowScene) {
        cover = [[UIWindow alloc] initWithWindowScene:window.windowScene];
        cover.frame = window.frame;
        cover.windowLevel = UIWindowLevelStatusBar + 1;
        cover.userInteractionEnabled = NO;
        cover.backgroundColor = UIColor.clearColor;
        UIViewController *holder = [UIViewController new];
        holder.view.backgroundColor = UIColor.clearColor;
        cover.rootViewController = holder;
        picture.frame = holder.view.bounds;
        [holder.view addSubview:picture];
        cover.hidden = NO;
    }
    __weak typeof(self) weakSelf = self;
    void (^finish)(BOOL) = ^(BOOL opened) {
        typeof(self) s = weakSelf;
        s.moving = NO;
        if (!cover) return;
        CGFloat w = cover.bounds.size.width;
        [UIView animateWithDuration:opened ? 0.28 : 0.2 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            if (opened) picture.transform = CGAffineTransformMakeTranslation(step > 0 ? -w : w, 0);
            else picture.alpha = 0;
        } completion:^(BOOL done) {
            cover.hidden = YES;  // the block holds the window until here
        }];
    };
    [self close:viewer then:^{
        typeof(self) s = weakSelf;
        BOOL opened = [s open:next index:step > 0 ? 0 : next.mediaCount - 1];
        if (!opened) PMSWLog(@"next post not opened");
        // X's own opening animation runs under the picture.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((opened ? 0.45 : 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            finish(opened);
        });
    }];
}

/// Closes X's viewer at once, as its close button does (presented or pushed).
- (void)close:(UIViewController *)viewer then:(void (^)(void))then {
    for (UIViewController *a = viewer; a; a = a.parentViewController) {
        UINavigationController *nav = a.navigationController;
        if (nav && a.parentViewController == nav) {
            NSUInteger i = [nav.viewControllers indexOfObjectIdenticalTo:a];
            if (i != NSNotFound && i > 0) {
                [nav popToViewController:nav.viewControllers[i - 1] animated:NO];
                dispatch_async(dispatch_get_main_queue(), then);
                return;
            }
        }
        if (!a.parentViewController && a.presentingViewController) {
            [a.presentingViewController dismissViewControllerAnimated:NO completion:^{
                dispatch_async(dispatch_get_main_queue(), then);
            }];
            return;
        }
    }
    then();
}

/// Shows a post in the profile's timeline and taps its media there, as a person would.
- (BOOL)open:(PMSWPost *)post index:(NSInteger)index {
    UIViewController *timeline = self.timeline;
    UIScrollView *list = PMSWValue(timeline, @"dataViewIfLoaded");
    if (!list) return NO;
    NSIndexPath *path = post.path;
    UIView *cell = nil;
    @try {
        if ([list isKindOfClass:UITableView.class]) {
            UITableView *t = (UITableView *)list;
            if (path.section >= t.numberOfSections || path.row >= [t numberOfRowsInSection:path.section]) return NO;
            [t scrollToRowAtIndexPath:path atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
            [t layoutIfNeeded];
            cell = [t cellForRowAtIndexPath:path];
        } else if ([list isKindOfClass:UICollectionView.class]) {
            UICollectionView *c = (UICollectionView *)list;
            NSIndexPath *item = [NSIndexPath indexPathForItem:path.row inSection:path.section];
            if (item.section >= c.numberOfSections || item.item >= [c numberOfItemsInSection:item.section]) return NO;
            [c scrollToItemAtIndexPath:item atScrollPosition:UICollectionViewScrollPositionCenteredVertically animated:NO];
            [c layoutIfNeeded];
            cell = [c cellForItemAtIndexPath:item];
        }
    } @catch (NSException *e) {
        PMSWLog([@"scroll failed: " stringByAppendingString:e.reason ?: e.name]);
        return NO;
    }
    if (!cell) return NO;

    Class media = objc_getClass("T1StatusPhotoVideoForwardView");
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:cell];
    T1StatusPhotoVideoForwardView *found = nil;
    while (stack.count && !found) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:media] && [PMSWValue(PMSWShown(PMSWStatus(((T1StatusPhotoVideoForwardView *)v).viewModel)), @"statusID") longLongValue] == post.statusID)
            found = (T1StatusPhotoVideoForwardView *)v;
        else
            [stack addObjectsFromArray:v.subviews];
    }
    if (!found) return NO;
    self.statusID = post.statusID;
    self.mediaCount = post.mediaCount;
    gPMSWReplaying = YES;
    @try {
        [found _t1_mediaTapActionAtIndex:(unsigned long long)MAX(0, MIN(index, post.mediaCount - 1))];
    } @finally {
        gPMSWReplaying = NO;
    }
    return YES;
}

@end

#pragma mark - Opening

/// After a tap on profile media: once X's viewer is up, it gets the left/right swipe.
static void PMSWWatchForViewer(PMSWSession *session, UIWindow *window, UIViewController *before, int tries) {
    if (session != gPMSWSession || tries <= 0 || !window) return;
    UIViewController *top = PMSWTop(window);
    if (top && top != before && !top.isBeingPresented) {
        [session attachTo:top];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        PMSWWatchForViewer(session, window, before, tries - 1);
    });
}

/// A tap on media in a post: on a profile, the session that follows X's viewer (nil elsewhere).
static PMSWSession *PMSWSessionFor(T1StatusPhotoVideoForwardView *view) {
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
    return s;
}

%hook T1StatusPhotoVideoForwardView
// Every tap on a post's photos and videos ends here (_t1_imageTapAction and inlineMediaViewWasTapped:withEvent:
// call it with index 0), before X's delegate opens its viewer. X opens it as always; the session only follows.
- (void)_t1_mediaTapActionAtIndex:(unsigned long long)index {
    PMSWSession *session = gPMSWReplaying ? gPMSWSession : nil;
    if (!gPMSWReplaying) {
        @try {
            session = PMSWSessionFor((T1StatusPhotoVideoForwardView *)self);
        } @catch (NSException *e) {
            PMSWLog([@"failed: " stringByAppendingString:e.reason ?: e.name]);
            session = nil;
        }
        gPMSWSession = session;
    }
    UIWindow *window = ((UIView *)self).window;
    UIViewController *before = session && window ? PMSWTop(window) : nil;
    %orig;
    if (session && window) PMSWWatchForViewer(session, window, before, 14);
}
%end
