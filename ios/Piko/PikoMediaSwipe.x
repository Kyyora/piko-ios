// Profile media viewer: tapping a photo, video or GIF in a post on someone's profile opens a full-screen
// viewer that swipes left and right through that account's media, post after post, as X's gallery used to.
// It reads the posts the profile timeline has already loaded and, near the end, asks the timeline for the
// next page (by scrolling it to its bottom, as a person would). It plays videos with the system player
// (AVPlayerViewController), not X's vertical immersive player.
//
// The "…" button carries "Include reposts" (the account's reposts and the posts it quotes; off: only its own
// posts), Save, Copy link and Share. Outside profiles, and for a post the timeline does not list (a quoted
// post's media, a thread module), the tap opens X's own viewer as before.
//
// Memory: the pager keeps only the page on screen and its neighbours; photos are downsampled to at most
// 2560 px and kept in a size-limited cache the system empties under memory pressure; a video's player
// exists only while its page is on screen.
#import <UIKit/UIKit.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "PikoBridge.h"
#import "PikoMenu.h"

@interface T1StatusPhotoVideoForwardView : UIView
@property (readonly, nonatomic) id viewModel;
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

static BOOL PMSWFlag(id obj, SEL sel) {
    return obj && [obj respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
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

#pragma mark - Items

/// One photo, video or GIF of a post.
@interface PMSWItem : NSObject
@property (nonatomic, copy) NSString *key;  // "<post id>:<media index>"
@property (nonatomic) long long statusID;
@property (nonatomic) long long authorID;
@property (nonatomic) NSInteger mediaIndex;
@property (nonatomic) NSInteger mediaCount;
@property (nonatomic) NSInteger type;  // X's mediaType: 1 photo, 2 video, 3 GIF
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *fallbackURL;  // a video's plain mp4, when its stream will not play
@property (nonatomic, copy) NSString *handle;
@property (nonatomic, copy) NSString *text;
@property (nonatomic) BOOL fromOthers;  // a repost, or the post a quote shows
@property (nonatomic, strong) id viewModel;
@end

@implementation PMSWItem
@end

/// The post a timeline item shows: the item itself or the post it wraps.
static id PMSWStatus(id item) {
    for (id o in @[ item ?: NSNull.null, PMSWValue(item, @"status") ?: NSNull.null, PMSWValue(item, @"tweet") ?: NSNull.null,
                    PMSWValue(item, @"statusViewModel") ?: NSNull.null, PMSWValue(item, @"twitterStatus") ?: NSNull.null ])
        if ([PMSWValue(o, @"statusID") longLongValue] > 0) return o;
    return nil;
}

static NSArray *PMSWMediaOf(id status) {
    NSArray *media = PMSWValue(PMSWValue(status, @"entities"), @"media");
    if (![media isKindOfClass:NSArray.class] || !media.count) media = PMSWValue(status, @"representedMediaEntities");
    return [media isKindOfClass:NSArray.class] ? media : @[];
}

/// A photo URL at X's "large" size (at most 2048 px), enough for a phone screen and its zoom.
static NSString *PMSWPhotoURL(NSString *u) {
    NSURLComponents *c = [NSURLComponents componentsWithString:u];
    if (!c) return nil;
    NSMutableArray *items = [NSMutableArray array];
    for (NSURLQueryItem *q in c.queryItems)
        if (![q.name isEqualToString:@"name"]) [items addObject:q];
    [items addObject:[NSURLQueryItem queryItemWithName:@"name" value:@"large"]];
    c.queryItems = items;
    return c.URL.absoluteString;
}

/// A video's adaptive stream (HLS, follows the connection) and its largest mp4; either may be nil.
static void PMSWVideoURLs(id media, NSString **stream, NSString **mp4) {
    long long mp4Rate = -1;
    for (id v in PMSWValue(PMSWValue(media, @"videoInfo"), @"variants")) {
        NSString *u = PMSWValue(v, @"url");
        NSString *type = PMSWValue(v, @"contentType");
        if (![u isKindOfClass:NSString.class] || ![type isKindOfClass:NSString.class]) continue;
        if ([type.lowercaseString containsString:@"mpegurl"]) {
            if (!*stream) *stream = u;
            continue;
        }
        long long rate = [PMSWValue(v, @"bitrate") longLongValue];
        if ([type isEqualToString:@"video/mp4"] && rate > mp4Rate) mp4Rate = rate, *mp4 = u;
    }
}

/// A post's text without the media link X appends to it.
static NSString *PMSWCaption(id status) {
    NSString *t = PMSWValue(status, @"text");
    if (![t isKindOfClass:NSString.class]) return @"";
    t = [t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange r = [t rangeOfString:@"https://t.co/" options:NSBackwardsSearch];
    if (r.location != NSNotFound && [t rangeOfString:@" " options:0 range:NSMakeRange(r.location, t.length - r.location)].location == NSNotFound)
        t = [[t substringToIndex:r.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return t;
}

static void PMSWAddMedia(id status, BOOL fromOthers, NSMutableArray *out, NSMutableSet *seen) {
    long long sid = [PMSWValue(status, @"statusID") longLongValue];
    NSArray *media = PMSWMediaOf(status);
    if (sid <= 0 || !media.count) return;
    NSString *handle = PMSWValue(status, @"fromUserName");
    NSString *text = PMSWCaption(status);
    long long author = [PMSWValue(status, @"fromUserID") longLongValue];
    for (NSUInteger i = 0; i < media.count; i++) {
        NSString *key = [NSString stringWithFormat:@"%lld:%lu", sid, (unsigned long)i];
        if ([seen containsObject:key]) continue;
        NSInteger type = [PMSWValue(media[i], @"mediaType") integerValue];
        NSString *url = nil, *fallback = nil;
        if (type == 1) {
            NSString *u = PMSWValue(media[i], @"mediaURL");
            url = [u isKindOfClass:NSString.class] ? PMSWPhotoURL(u) : nil;
        } else if (type == 2 || type == 3) {
            NSString *stream = nil, *mp4 = nil;
            PMSWVideoURLs(media[i], &stream, &mp4);
            url = stream ?: mp4;
            if (mp4 && ![mp4 isEqualToString:url]) fallback = mp4;
        }
        if (!url.length) continue;
        PMSWItem *it = [PMSWItem new];
        it.key = key;
        it.statusID = sid;
        it.authorID = author;
        it.mediaIndex = i;
        it.mediaCount = media.count;
        it.type = type;
        it.url = url;
        it.fallbackURL = fallback;
        it.handle = [handle isKindOfClass:NSString.class] ? [handle stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"@"]] : nil;
        it.text = text;
        it.fromOthers = fromOthers;
        it.viewModel = status;
        [seen addObject:key];
        [out addObject:it];
    }
}

/// Every photo, video and GIF in the posts a timeline has loaded, in its order. The account's own posts, and
/// (marked fromOthers) the posts it reposted and the posts its posts quote.
static NSArray<PMSWItem *> *PMSWGather(UIViewController *timeline, long long owner) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSArray *sections = PMSWValue(timeline, @"sections");
    if (![sections isKindOfClass:NSArray.class]) return out;
    for (id sec in sections) {
        NSArray *items = [sec isKindOfClass:NSArray.class] ? sec : PMSWValue(sec, @"items");
        if (![items isKindOfClass:NSArray.class]) continue;
        for (id item in items) {
            id status = PMSWStatus(item);
            if (!status) continue;
            id shown = PMSWValue(status, @"representedStatus") ?: status;
            long long author = [PMSWValue(shown, @"fromUserID") longLongValue];
            BOOL own = owner <= 0 || author == owner;
            PMSWAddMedia(shown, !own, out, seen);
            id quoted = PMSWValue(shown, @"quotedStatus");
            if (quoted) PMSWAddMedia(quoted, owner <= 0 || [PMSWValue(quoted, @"fromUserID") longLongValue] != owner, out, seen);
            if (out.count >= 3000) return out;  // far more than anyone swipes through; a bound all the same
        }
    }
    return out;
}

/// A cheap signature of what a timeline holds, to notice new pages without walking every post.
static NSUInteger PMSWTimelineSize(UIViewController *timeline) {
    NSArray *sections = PMSWValue(timeline, @"sections");
    if (![sections isKindOfClass:NSArray.class]) return 0;
    NSUInteger n = 0;
    for (id sec in sections) {
        NSArray *items = [sec isKindOfClass:NSArray.class] ? sec : PMSWValue(sec, @"items");
        if ([items isKindOfClass:NSArray.class]) n += items.count;
    }
    return n;
}

#pragma mark - Photos

static NSCache<NSString *, UIImage *> *PMSWImages(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = 96 * 1024 * 1024;
    });
    return cache;
}

/// Loads a photo (decoded off the main thread, at most 2560 px), at most once at a time per URL.
static void PMSWLoadImage(NSString *url, void (^done)(UIImage *image)) {
    UIImage *cached = [PMSWImages() objectForKey:url];
    if (cached) {
        if (done) done(cached);
        return;
    }
    static NSMutableDictionary<NSString *, NSMutableArray *> *waiting;
    if (!waiting) waiting = [NSMutableDictionary dictionary];
    NSMutableArray *list = waiting[url];
    if (list) {
        if (done) [list addObject:[done copy]];
        return;
    }
    list = [NSMutableArray array];
    if (done) [list addObject:[done copy]];
    waiting[url] = list;
    NSURL *u = [NSURL URLWithString:url];
    if (!u) {
        [waiting removeObjectForKey:url];
        if (done) done(nil);
        return;
    }
    [[NSURLSession.sharedSession dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = nil;
        if (data.length) {
            CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
            if (src) {
                NSDictionary *opts = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
                    (id)kCGImageSourceCreateThumbnailWithTransform : @YES,
                    (id)kCGImageSourceShouldCacheImmediately : @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize : @2560,
                };
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
                if (cg) {
                    image = [UIImage imageWithCGImage:cg];
                    CGImageRelease(cg);
                }
                CFRelease(src);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (image) [PMSWImages() setObject:image forKey:url cost:(NSUInteger)(image.size.width * image.size.height * 4)];
            NSArray *callbacks = waiting[url];
            [waiting removeObjectForKey:url];
            for (void (^cb)(UIImage *) in callbacks) cb(image);
        });
    }] resume];
}

#pragma mark - Pages

@interface PMSWPlayerView : UIView
@property (nonatomic, readonly) AVPlayerLayer *playerLayer;
@end

@implementation PMSWPlayerView
+ (Class)layerClass {
    return AVPlayerLayer.class;
}
- (AVPlayerLayer *)playerLayer {
    return (AVPlayerLayer *)self.layer;
}
@end

@class PMSWViewer;

/// One photo, video or GIF, full screen.
@interface PMSWPage : UIViewController <UIScrollViewDelegate>
@property (nonatomic, strong) PMSWItem *item;
@property (nonatomic, weak) PMSWViewer *viewer;
@property (nonatomic, strong) UIScrollView *zoom;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) AVPlayerViewController *playerController;
@property (nonatomic, strong) PMSWPlayerView *gifView;
@property (nonatomic, strong) AVQueuePlayer *gifPlayer;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic) BOOL active;
@property (nonatomic, strong) AVPlayerItem *watchedItem;
@property (nonatomic) BOOL triedFallback;
@property (nonatomic, strong) UILabel *errorLabel;
- (BOOL)isZoomed;
- (void)activate;
- (void)deactivate;
@end

@interface PMSWViewer : UIViewController <UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate>
- (void)toggleChrome;
- (void)videoWillPlay;
@end

@implementation PMSWPage

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    if (self.item.type == 1) [self buildPhoto];
    else if (self.item.type == 3) [self buildGIF];
    else [self buildVideo];
}

- (void)buildPhoto {
    UIScrollView *z = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    z.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    z.delegate = self;
    z.minimumZoomScale = 1;
    z.maximumZoomScale = 4;
    z.showsVerticalScrollIndicator = NO;
    z.showsHorizontalScrollIndicator = NO;
    z.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    z.decelerationRate = UIScrollViewDecelerationRateFast;
    [self.view addSubview:z];
    self.zoom = z;

    UIImageView *iv = [UIImageView new];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.accessibilityIgnoresInvertColors = YES;
    [z addSubview:iv];
    self.imageView = iv;

    UITapGestureRecognizer *two = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(doubleTap:)];
    two.numberOfTapsRequired = 2;
    [z addGestureRecognizer:two];
    UITapGestureRecognizer *one = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(singleTap)];
    [one requireGestureRecognizerToFail:two];
    [z addGestureRecognizer:one];

    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spin.color = UIColor.whiteColor;
    spin.hidesWhenStopped = YES;
    spin.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:spin];
    [NSLayoutConstraint activateConstraints:@[
        [spin.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [spin.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];
    self.spinner = spin;

    __weak typeof(self) weakSelf = self;
    NSString *url = self.item.url;
    UIImage *cached = [PMSWImages() objectForKey:url];
    if (cached) {
        self.imageView.image = cached;
    } else {
        [spin startAnimating];
        PMSWLoadImage(url, ^(UIImage *image) {
            typeof(self) s = weakSelf;
            if (!s || ![s.item.url isEqualToString:url]) return;
            [s.spinner stopAnimating];
            s.imageView.image = image;
            [s.view setNeedsLayout];
        });
    }
}

- (void)buildGIF {
    PMSWPlayerView *v = [[PMSWPlayerView alloc] initWithFrame:self.view.bounds];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    [self.view addSubview:v];
    self.gifView = v;
    UITapGestureRecognizer *one = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(singleTap)];
    [v addGestureRecognizer:one];
}

- (void)buildVideo {
    AVPlayerViewController *p = [AVPlayerViewController new];
    p.showsPlaybackControls = YES;
    p.videoGravity = AVLayerVideoGravityResizeAspect;
    p.allowsPictureInPicturePlayback = NO;
    p.updatesNowPlayingInfoCenter = NO;
    p.entersFullScreenWhenPlaybackBegins = NO;
    p.exitsFullScreenWhenPlaybackEnds = NO;
    p.view.backgroundColor = UIColor.clearColor;
    [self addChildViewController:p];
    p.view.frame = self.view.bounds;
    p.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:p.view];
    [p didMoveToParentViewController:self];
    self.playerController = p;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.zoom || self.zoom.zoomScale != 1) return;
    CGSize box = self.zoom.bounds.size;
    UIImage *img = self.imageView.image;
    CGSize fit = box;
    if (img && img.size.width > 0 && img.size.height > 0) {
        CGFloat s = MIN(box.width / img.size.width, box.height / img.size.height);
        fit = CGSizeMake(floor(img.size.width * s), floor(img.size.height * s));
    }
    self.imageView.frame = CGRectMake(0, 0, fit.width, fit.height);
    self.zoom.contentSize = fit;
    [self centerImage];
}

- (void)centerImage {
    CGSize box = self.zoom.bounds.size, content = self.zoom.contentSize;
    CGFloat x = MAX(0, (box.width - content.width) / 2), y = MAX(0, (box.height - content.height) / 2);
    self.zoom.contentInset = UIEdgeInsetsMake(y, x, y, x);
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.imageView;
}

- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    [self centerImage];
}

- (BOOL)isZoomed {
    return self.zoom && self.zoom.zoomScale > self.zoom.minimumZoomScale + 0.01;
}

- (void)doubleTap:(UITapGestureRecognizer *)g {
    if (!self.imageView.image) return;
    if ([self isZoomed]) {
        [self.zoom setZoomScale:1 animated:YES];
        return;
    }
    CGPoint p = [g locationInView:self.imageView];
    CGFloat scale = 2.5;
    CGSize box = self.zoom.bounds.size;
    CGRect r = CGRectMake(p.x - box.width / scale / 2, p.y - box.height / scale / 2, box.width / scale, box.height / scale);
    [self.zoom zoomToRect:r animated:YES];
}

- (void)singleTap {
    [self.viewer toggleChrome];
}

- (void)activate {
    if (self.active) return;
    self.active = YES;
    NSURL *url = [NSURL URLWithString:self.item.url];
    if (!url) return;
    if (self.playerController) {
        if (!self.playerController.player) {
            AVPlayer *player = [AVPlayer playerWithURL:url];
            player.muted = NO;
            player.volume = 1;
            self.playerController.player = player;
            [self watch:player.currentItem];
        }
        [self.viewer videoWillPlay];
        [self.playerController.player play];
    } else if (self.gifView) {
        if (!self.gifPlayer) {
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
            self.gifPlayer = [AVQueuePlayer queuePlayerWithItems:@[]];
            self.gifPlayer.muted = YES;
            self.looper = [AVPlayerLooper playerLooperWithPlayer:self.gifPlayer templateItem:item];
            self.gifView.playerLayer.player = self.gifPlayer;
        }
        [self.gifPlayer play];
    }
}

static char PMSWStatusContext;

- (void)watch:(AVPlayerItem *)item {
    if (self.watchedItem) [self.watchedItem removeObserver:self forKeyPath:@"status" context:&PMSWStatusContext];
    self.watchedItem = item;
    if (item) [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionInitial context:&PMSWStatusContext];
}

- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != &PMSWStatusContext) {
        [super observeValueForKeyPath:path ofObject:object change:change context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        AVPlayerItem *item = object;
        if (item != self.watchedItem || item.status != AVPlayerItemStatusFailed) return;
        PMSWLog([NSString stringWithFormat:@"video failed (%@): %@", item == self.watchedItem && self.triedFallback ? @"mp4" : @"stream",
                                           item.error.localizedDescription ?: @"?"]);
        NSURL *mp4 = self.triedFallback || !self.item.fallbackURL ? nil : [NSURL URLWithString:self.item.fallbackURL];
        if (mp4) {
            // The adaptive stream would not play: the plain mp4 instead.
            self.triedFallback = YES;
            AVPlayerItem *next = [AVPlayerItem playerItemWithURL:mp4];
            [self.playerController.player replaceCurrentItemWithPlayerItem:next];
            [self watch:next];
            if (self.active) [self.playerController.player play];
            return;
        }
        [self showError:item.error];
    });
}

/// The reason a video will not play, on its page.
- (void)showError:(NSError *)error {
    if (!self.errorLabel) {
        UILabel *l = [UILabel new];
        l.numberOfLines = 0;
        l.textAlignment = NSTextAlignmentCenter;
        l.textColor = [UIColor colorWithWhite:1 alpha:0.85];
        l.font = [UIFont systemFontOfSize:14];
        l.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:l];
        [NSLayoutConstraint activateConstraints:@[
            [l.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
            [l.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
            [l.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32],
        ]];
        self.errorLabel = l;
    }
    NSString *why = error.localizedFailureReason ?: error.localizedDescription ?: @"";
    self.errorLabel.text = [NSString stringWithFormat:@"%@\n%@", PMSWText(@"piko_media_swipe_video_failed", @"This video can't be played here."), why];
}

- (void)deactivate {
    if (!self.active) return;
    self.active = NO;
    [self.playerController.player pause];
    [self.gifPlayer pause];
}

- (void)dealloc {
    if (_watchedItem) [_watchedItem removeObserver:self forKeyPath:@"status" context:&PMSWStatusContext];
    [_playerController.player pause];
    _playerController.player = nil;
    [_looper disableLooping];
    [_gifPlayer pause];
}

@end

#pragma mark - Viewer

@interface PMSWViewer ()
@property (nonatomic, weak) UIViewController *timeline;
@property (nonatomic) long long owner;
@property (nonatomic) long long tappedStatusID;
@property (nonatomic, copy) NSArray<PMSWItem *> *all;
@property (nonatomic, copy) NSArray<PMSWItem *> *items;
@property (nonatomic) BOOL includeReposts;
@property (nonatomic, strong) UIPageViewController *pager;
@property (nonatomic, strong) UIView *dim;
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, strong) UILabel *handleLabel;
@property (nonatomic, strong) UILabel *textLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UIActivityIndicatorView *loading;
@property (nonatomic, strong) CAGradientLayer *topShade;
@property (nonatomic, strong) CAGradientLayer *bottomShade;
@property (nonatomic) BOOL chromeHidden;
@property (nonatomic, strong) NSTimer *watch;
@property (nonatomic) NSUInteger timelineSize;
@property (nonatomic) CFAbsoluteTime lastLoadAt;
@property (nonatomic) NSInteger fruitlessLoads;
@property (nonatomic) BOOL movedTimeline;
@property (nonatomic) CGPoint timelineOffset;
@property (nonatomic, strong) id audioToken;
@property (nonatomic, copy) NSString *audioCategory;
@property (nonatomic, copy) NSString *audioMode;
@property (nonatomic) AVAudioSessionCategoryOptions audioOptions;
@end

@implementation PMSWViewer

- (instancetype)initWithTimeline:(UIViewController *)timeline owner:(long long)owner all:(NSArray *)all start:(PMSWItem *)start {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _timeline = timeline;
        _owner = owner;
        _tappedStatusID = start.statusID;
        _all = [all copy];
        _includeReposts = [PikoDefaults() boolForKey:PMSWRepostsKey];
        _items = [self filtered:_all];
        _timelineSize = PMSWTimelineSize(timeline);
        // Full screen (not over it): X's own videos on the profile behind stop while the viewer is open.
        self.modalPresentationStyle = UIModalPresentationFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        self.modalPresentationCapturesStatusBarAppearance = YES;
    }
    return self;
}

/// The items "Include reposts" shows (the post that was tapped always stays).
- (NSArray *)filtered:(NSArray *)all {
    if (self.includeReposts) return all;
    NSMutableArray *out = [NSMutableArray array];
    for (PMSWItem *it in all)
        if (!it.fromOthers || it.statusID == self.tappedStatusID) [out addObject:it];
    return out;
}

- (PMSWPage *)pageFor:(PMSWItem *)item {
    PMSWPage *p = [PMSWPage new];
    p.item = item;
    p.viewer = self;
    return p;
}

- (PMSWPage *)currentPage {
    id p = self.pager.viewControllers.firstObject;
    return [p isKindOfClass:PMSWPage.class] ? p : nil;
}

- (NSUInteger)indexOf:(PMSWItem *)item {
    return item ? [self.items indexOfObjectIdenticalTo:item] : NSNotFound;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    UIView *dim = [[UIView alloc] initWithFrame:self.view.bounds];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dim.backgroundColor = UIColor.blackColor;
    [self.view addSubview:dim];
    self.dim = dim;

    UIPageViewController *pager = [[UIPageViewController alloc] initWithTransitionStyle:UIPageViewControllerTransitionStyleScroll
                                                                  navigationOrientation:UIPageViewControllerNavigationOrientationHorizontal
                                                                                options:@{UIPageViewControllerOptionInterPageSpacingKey : @16}];
    pager.dataSource = self;
    pager.delegate = self;
    [self addChildViewController:pager];
    pager.view.frame = self.view.bounds;
    pager.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    pager.view.backgroundColor = UIColor.clearColor;
    [self.view addSubview:pager.view];
    [pager didMoveToParentViewController:self];
    self.pager = pager;

    [self buildChrome];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
    pan.delegate = self;
    [self.view addGestureRecognizer:pan];
}

- (void)start:(PMSWItem *)item {
    [self loadViewIfNeeded];
    PMSWPage *page = [self pageFor:item];
    [self.pager setViewControllers:@[ page ] direction:UIPageViewControllerNavigationDirectionForward animated:NO completion:nil];
    [self showInfo];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [[self currentPage] activate];
    [self nearEnd];
    if (!self.watch) {
        __weak typeof(self) weakSelf = self;
        self.watch = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
            typeof(self) s = weakSelf;
            if (!s) [t invalidate];
            else [s refresh];
        }];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[self currentPage] deactivate];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!self.isBeingDismissed) return;  // only when closing, not under a share sheet
    [self.watch invalidate];
    self.watch = nil;
    [self restoreTimeline];
    [self restoreAudio];
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return self.chromeHidden;
}

#pragma mark Chrome

- (UIButton *)roundButton:(NSString *)symbol label:(NSString *)label {
    UIButtonConfiguration *c = [UIButtonConfiguration filledButtonConfiguration];
    c.image = [UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]];
    c.baseForegroundColor = UIColor.whiteColor;
    c.baseBackgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    c.contentInsets = NSDirectionalEdgeInsetsMake(9, 9, 9, 9);
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
    b.accessibilityLabel = label;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[ [b.widthAnchor constraintEqualToConstant:36], [b.heightAnchor constraintEqualToConstant:36] ]];
    return b;
}

- (void)buildChrome {
    UIView *top = [UIView new], *bottom = [UIView new];
    for (UIView *v in @[ top, bottom ]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:v];
    }
    self.topBar = top;
    self.bottomBar = bottom;

    self.topShade = [CAGradientLayer layer];
    self.topShade.colors = @[ (id)[UIColor colorWithWhite:0 alpha:0.55].CGColor, (id)UIColor.clearColor.CGColor ];
    [top.layer addSublayer:self.topShade];
    self.bottomShade = [CAGradientLayer layer];
    self.bottomShade.colors = @[ (id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:0.65].CGColor ];
    [bottom.layer addSublayer:self.bottomShade];

    UIButton *close = [self roundButton:@"xmark" label:PMSWText(@"piko_media_swipe_close", @"Close")];
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    UIButton *more = [self roundButton:@"ellipsis" label:PMSWText(@"piko_media_swipe_more", @"More")];
    more.showsMenuAsPrimaryAction = YES;
    __weak typeof(self) weakSelf = self;
    more.menu = [UIMenu menuWithChildren:@[ [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        typeof(self) s = weakSelf;
        completion(s ? [s menuItems] : @[]);
    }] ]];
    self.moreButton = more;

    UILabel *count = [UILabel new];
    count.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    count.textColor = UIColor.whiteColor;
    count.textAlignment = NSTextAlignmentCenter;
    count.translatesAutoresizingMaskIntoConstraints = NO;
    self.countLabel = count;

    UIActivityIndicatorView *loading = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    loading.color = UIColor.whiteColor;
    loading.hidesWhenStopped = YES;
    loading.translatesAutoresizingMaskIntoConstraints = NO;
    self.loading = loading;

    for (UIView *v in @[ close, more, count, loading ]) [top addSubview:v];

    UILabel *handle = [UILabel new];
    handle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    handle.textColor = UIColor.whiteColor;
    UILabel *text = [UILabel new];
    text.font = [UIFont systemFontOfSize:15];
    text.textColor = [UIColor colorWithWhite:1 alpha:0.92];
    text.numberOfLines = 3;
    for (UILabel *l in @[ handle, text ]) {
        l.translatesAutoresizingMaskIntoConstraints = NO;
        l.adjustsFontForContentSizeCategory = YES;
        [bottom addSubview:l];
    }
    self.handleLabel = handle;
    self.textLabel = text;

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [top.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [top.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [top.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [top.bottomAnchor constraintEqualToAnchor:safe.topAnchor constant:52],
        [close.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:14],
        [close.bottomAnchor constraintEqualToAnchor:top.bottomAnchor constant:-8],
        [more.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-14],
        [more.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
        [count.centerXAnchor constraintEqualToAnchor:top.centerXAnchor],
        [count.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
        [loading.leadingAnchor constraintEqualToAnchor:count.trailingAnchor constant:8],
        [loading.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],

        [bottom.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [bottom.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [bottom.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [handle.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [handle.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-16],
        [handle.topAnchor constraintEqualToAnchor:bottom.topAnchor constant:28],
        [text.leadingAnchor constraintEqualToAnchor:handle.leadingAnchor],
        [text.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [text.topAnchor constraintEqualToAnchor:handle.bottomAnchor constant:3],
        [text.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.topShade.frame = self.topBar.bounds;
    self.bottomShade.frame = self.bottomBar.bounds;
    [CATransaction commit];
}

- (void)showInfo {
    PMSWItem *it = [self currentPage].item;
    if (!it) return;
    NSString *handle = it.handle.length ? [@"@" stringByAppendingString:it.handle] : @"";
    self.handleLabel.text = it.fromOthers && handle.length ? [@"↻ " stringByAppendingString:handle] : handle;
    self.textLabel.text = it.text;
    self.countLabel.text = it.mediaCount > 1 ? [NSString stringWithFormat:@"%ld / %ld", (long)it.mediaIndex + 1, (long)it.mediaCount] : nil;
    // A video's own controls sit at the bottom: its caption gives them the room.
    self.bottomBar.hidden = it.type == 2;
}

- (void)toggleChrome {
    self.chromeHidden = !self.chromeHidden;
    [UIView animateWithDuration:0.2 animations:^{
        self.topBar.alpha = self.chromeHidden ? 0 : 1;
        self.bottomBar.alpha = self.chromeHidden ? 0 : 1;
    }];
    [self setNeedsUpdateOfHomeIndicatorAutoHidden];
}

- (NSArray<UIMenuElement *> *)menuItems {
    __weak typeof(self) weakSelf = self;
    UIAction *reposts = [UIAction actionWithTitle:PMSWText(@"piko_media_swipe_include_reposts", @"Include reposts")
                                            image:[UIImage systemImageNamed:@"arrow.2.squarepath"]
                                       identifier:nil
                                          handler:^(UIAction *a) { [weakSelf setReposts:!weakSelf.includeReposts]; }];
    reposts.state = self.includeReposts ? UIMenuElementStateOn : UIMenuElementStateOff;

    PMSWItem *it = [self currentPage].item;
    if (!it) return @[ reposts ];
    NSString *link = [NSString stringWithFormat:@"https://x.com/%@/status/%lld", it.handle.length ? it.handle : @"i", it.statusID];
    UIAction *save = [UIAction actionWithTitle:PMSWText(@"piko_media_swipe_save", @"Save")
                                         image:[UIImage systemImageNamed:@"arrow.down.to.line"]
                                    identifier:nil
                                       handler:^(UIAction *a) {
                                           if (!PikoDownloadPost(it.viewModel)) PikoToast(PikoString(@"piko_pref_native_downloader_no_media"));
                                       }];
    UIAction *copy = [UIAction actionWithTitle:PMSWText(@"piko_media_swipe_copy_link", @"Copy link")
                                         image:[UIImage systemImageNamed:@"link"]
                                    identifier:nil
                                       handler:^(UIAction *a) { UIPasteboard.generalPasteboard.string = link; }];
    UIAction *share = [UIAction actionWithTitle:PMSWText(@"piko_media_swipe_share", @"Share")
                                          image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                     identifier:nil
                                        handler:^(UIAction *a) { [weakSelf share:link]; }];
    UIMenu *post = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[ save, copy, share ]];
    return @[ [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[ reposts ]], post ];
}

- (void)share:(NSString *)link {
    NSURL *url = [NSURL URLWithString:link];
    if (!url) return;
    UIActivityViewController *a = [[UIActivityViewController alloc] initWithActivityItems:@[ url ] applicationActivities:nil];
    a.popoverPresentationController.sourceView = self.moreButton;
    [self presentViewController:a animated:YES completion:nil];
}

- (void)setReposts:(BOOL)on {
    self.includeReposts = on;
    [PikoDefaults() setBool:on forKey:PMSWRepostsKey];
    PMSWItem *current = [self currentPage].item;
    self.items = [self filtered:self.all];
    // Stay on the same photo; if it is now hidden, on the next one shown (else the one before).
    PMSWItem *target = nil;
    NSUInteger at = current ? [self.all indexOfObjectIdenticalTo:current] : NSNotFound;
    if (at != NSNotFound) {
        for (NSUInteger i = at; i < self.all.count && !target; i++)
            if ([self.items indexOfObjectIdenticalTo:self.all[i]] != NSNotFound) target = self.all[i];
        for (NSInteger i = (NSInteger)at - 1; i >= 0 && !target; i--)
            if ([self.items indexOfObjectIdenticalTo:self.all[i]] != NSNotFound) target = self.all[i];
    }
    if (!target) target = self.items.firstObject;
    if (!target) return;
    if (target == current) {
        // Same page, new neighbours: hand the pager the page again so it asks for them anew.
        [self.pager setViewControllers:@[ [self currentPage] ] direction:UIPageViewControllerNavigationDirectionForward animated:NO completion:nil];
        return;
    }
    [[self currentPage] deactivate];
    [self.pager setViewControllers:@[ [self pageFor:target] ] direction:UIPageViewControllerNavigationDirectionForward animated:NO completion:nil];
    [self showInfo];
    [[self currentPage] activate];
    [self nearEnd];
}

#pragma mark Paging

- (UIViewController *)pageViewController:(UIPageViewController *)pvc viewControllerBeforeViewController:(UIViewController *)vc {
    NSUInteger i = [self indexOf:((PMSWPage *)vc).item];
    if (i == NSNotFound || i == 0) return nil;
    return [self pageFor:self.items[i - 1]];
}

- (UIViewController *)pageViewController:(UIPageViewController *)pvc viewControllerAfterViewController:(UIViewController *)vc {
    NSUInteger i = [self indexOf:((PMSWPage *)vc).item];
    if (i == NSNotFound) return nil;
    if (i + 1 >= self.items.count) {
        [self loadMore];
        return nil;
    }
    return [self pageFor:self.items[i + 1]];
}

- (void)pageViewController:(UIPageViewController *)pvc didFinishAnimating:(BOOL)finished previousViewControllers:(NSArray *)previous transitionCompleted:(BOOL)completed {
    if (!completed) return;
    for (PMSWPage *p in previous)
        if (p != [self currentPage]) [p deactivate];
    [[self currentPage] activate];
    [self showInfo];
    [self prefetch];
    [self nearEnd];
}

/// The photos either side of the current one, so a swipe shows them at once.
- (void)prefetch {
    NSUInteger i = [self indexOf:[self currentPage].item];
    if (i == NSNotFound) return;
    for (NSInteger d = -1; d <= 2; d++) {
        NSInteger j = (NSInteger)i + d;
        if (d == 0 || j < 0 || j >= (NSInteger)self.items.count) continue;
        PMSWItem *it = self.items[j];
        if (it.type == 1) PMSWLoadImage(it.url, nil);
    }
}

- (void)nearEnd {
    NSUInteger i = [self indexOf:[self currentPage].item];
    if (i != NSNotFound && i + 4 >= self.items.count) [self loadMore];
}

#pragma mark Loading more

/// Asks the profile's timeline for its next page, as reaching its end does.
- (void)loadMore {
    UIViewController *timeline = self.timeline;
    UIScrollView *list = PMSWValue(timeline, @"dataViewIfLoaded");
    if (![list isKindOfClass:UIScrollView.class] || self.fruitlessLoads >= 4) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - self.lastLoadAt < 1.5) return;
    self.lastLoadAt = now;
    if (!self.movedTimeline) {
        self.movedTimeline = YES;
        self.timelineOffset = list.contentOffset;
    }
    UIEdgeInsets inset = list.adjustedContentInset;
    CGFloat bottom = MAX(-inset.top, list.contentSize.height - list.bounds.size.height + inset.bottom);
    [list setContentOffset:CGPointMake(list.contentOffset.x, bottom) animated:NO];
    self.fruitlessLoads++;
    [self.loading startAnimating];
    PMSWLog([NSString stringWithFormat:@"load more (%lu items)", (unsigned long)self.items.count]);
}

/// Picks up the posts the timeline has added (checked once a second while the viewer is open).
- (void)refresh {
    UIViewController *timeline = self.timeline;
    if (!timeline) {
        [self.loading stopAnimating];
        return;
    }
    if (self.loading.isAnimating && CFAbsoluteTimeGetCurrent() - self.lastLoadAt > 4) [self.loading stopAnimating];
    NSUInteger size = PMSWTimelineSize(timeline);
    if (size == self.timelineSize) return;
    self.timelineSize = size;
    NSArray<PMSWItem *> *fresh = PMSWGather(timeline, self.owner);
    NSMutableSet *known = [NSMutableSet set];
    for (PMSWItem *it in self.all) [known addObject:it.key];
    NSMutableArray *added = [NSMutableArray array];
    for (PMSWItem *it in fresh)
        if (![known containsObject:it.key]) [added addObject:it];
    if (!added.count) return;
    self.fruitlessLoads = 0;
    [self.loading stopAnimating];
    BOOL wasLast = [self indexOf:[self currentPage].item] + 1 >= self.items.count;
    self.all = [self.all arrayByAddingObjectsFromArray:added];
    self.items = [self filtered:self.all];
    PMSWLog([NSString stringWithFormat:@"+%lu media, %lu shown", (unsigned long)added.count, (unsigned long)self.items.count]);
    // The pager remembers there was nothing after the last page: hand it the page again.
    if (wasLast && [self currentPage] && !self.pager.view.layer.animationKeys.count)
        [self.pager setViewControllers:@[ [self currentPage] ] direction:UIPageViewControllerNavigationDirectionForward animated:NO completion:nil];
    [self nearEnd];
}

- (void)restoreTimeline {
    if (!self.movedTimeline) return;
    self.movedTimeline = NO;
    UIScrollView *list = PMSWValue(self.timeline, @"dataViewIfLoaded");
    if ([list isKindOfClass:UIScrollView.class]) [list setContentOffset:self.timelineOffset animated:NO];
}

#pragma mark Sound

/// A video plays with sound (even with the ring switch off), as in X's own player; the app's sound settings
/// come back when the viewer closes. X's players share the audio session through TAVSharedAudioSession (each
/// asks it for a category and holds a token); the viewer asks the same way, so X does not set it back.
- (void)videoWillPlay {
    if (self.audioToken || self.audioCategory) return;
    Class tav = objc_getClass("TAVSharedAudioSession");
    SEL shared = NSSelectorFromString(@"sharedSession"), request = NSSelectorFromString(@"requestCategory:mode:options:label:");
    id session = [tav respondsToSelector:shared] ? ((id (*)(id, SEL))objc_msgSend)(tav, shared) : nil;
    if ([session respondsToSelector:request]) {
        @try {
            self.audioToken = ((id (*)(id, SEL, NSString *, NSString *, unsigned long long, NSString *))objc_msgSend)(
                session, request, AVAudioSessionCategoryPlayback, AVAudioSessionModeMoviePlayback, 0, @"PikoMediaViewer");
        } @catch (__unused id e) {
            self.audioToken = nil;
        }
        PMSWLog([NSString stringWithFormat:@"audio token %@", self.audioToken ? NSStringFromClass([self.audioToken class]) : @"none"]);
        if (self.audioToken) {
            [AVAudioSession.sharedInstance setActive:YES error:nil];
            return;
        }
    }
    AVAudioSession *s = AVAudioSession.sharedInstance;
    self.audioCategory = s.category;
    self.audioMode = s.mode;
    self.audioOptions = s.categoryOptions;
    [s setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:nil];
    [s setActive:YES error:nil];
}

- (void)restoreAudio {
    if (self.audioToken) {
        id token = self.audioToken;
        self.audioToken = nil;
        if ([token respondsToSelector:@selector(invalidate)]) [token invalidate];
        return;
    }
    if (!self.audioCategory) return;
    NSString *category = self.audioCategory, *mode = self.audioMode ?: AVAudioSessionModeDefault;
    AVAudioSessionCategoryOptions options = self.audioOptions;
    self.audioCategory = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVAudioSession *s = AVAudioSession.sharedInstance;
        [s setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
        [s setCategory:category mode:mode options:options error:nil];
    });
}

#pragma mark Closing

- (void)close {
    [self restoreTimeline];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (![g isKindOfClass:UIPanGestureRecognizer.class]) return YES;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:self.view];
    return fabs(v.y) > fabs(v.x) * 1.3 && ![[self currentPage] isZoomed];
}

/// Swipe down (or up) to close, as X's media viewer.
- (void)pan:(UIPanGestureRecognizer *)g {
    CGFloat dy = [g translationInView:self.view].y;
    UIView *content = self.pager.view;
    switch (g.state) {
        case UIGestureRecognizerStateBegan:
            [self restoreTimeline];
            break;
        case UIGestureRecognizerStateChanged: {
            CGFloat progress = MIN(1, fabs(dy) / 400);
            content.transform = CGAffineTransformScale(CGAffineTransformMakeTranslation(0, dy), 1 - progress * 0.15, 1 - progress * 0.15);
            self.dim.alpha = 1 - progress;
            self.topBar.alpha = self.bottomBar.alpha = self.chromeHidden ? 0 : MAX(0, 1 - progress * 3);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGFloat vy = [g velocityInView:self.view].y;
            BOOL dismiss = g.state == UIGestureRecognizerStateEnded && (fabs(dy) > 120 || fabs(vy) > 900);
            if (dismiss) {
                [[self currentPage] deactivate];
                CGFloat h = self.view.bounds.size.height;
                [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                    content.transform = CGAffineTransformMakeTranslation(0, dy >= 0 ? h : -h);
                    self.dim.alpha = 0;
                } completion:^(BOOL done) {
                    [self dismissViewControllerAnimated:NO completion:nil];
                }];
            } else {
                [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:0 animations:^{
                    content.transform = CGAffineTransformIdentity;
                    self.dim.alpha = 1;
                    self.topBar.alpha = self.bottomBar.alpha = self.chromeHidden ? 0 : 1;
                } completion:nil];
            }
            break;
        }
        default:
            break;
    }
}

- (void)dealloc {
    [_watch invalidate];
}

@end

#pragma mark - Opening

static UIViewController *PMSWController(UIResponder *r, Class cls) {
    for (; r; r = r.nextResponder)
        if ([r isKindOfClass:cls]) return (UIViewController *)r;
    return nil;
}

/// The profile a view is on (its screen, through the responder chain or the view controllers above it).
static UIViewController *PMSWProfile(UIViewController *timeline) {
    Class profile = objc_getClass("T1ProfileViewController");
    if (!profile) return nil;
    UIViewController *p = PMSWController(timeline, profile);
    for (UIViewController *c = timeline; c && !p; c = c.parentViewController)
        if ([c isKindOfClass:profile]) p = c;
    return p;
}

static UIViewController *PMSWTop(UIView *from) {
    UIViewController *top = from.window.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
    return top;
}

/// Opens the viewer for a tap on media at `index` in a profile post; NO leaves the tap to X.
static BOOL PMSWOpen(T1StatusPhotoVideoForwardView *view, NSUInteger index) {
    if (PMSWFlag(view, NSSelectorFromString(@"isShowingAd"))) return NO;
    Class timelineClass = objc_getClass("TFNItemsDataViewController");
    UIViewController *timeline = timelineClass ? PMSWController(view, timelineClass) : nil;
    UIViewController *profile = timeline ? PMSWProfile(timeline) : nil;
    if (!profile) return NO;

    id tapped = PMSWStatus(view.viewModel);
    id shown = PMSWValue(tapped, @"representedStatus") ?: tapped;
    long long sid = [PMSWValue(shown, @"statusID") longLongValue];
    if (sid <= 0) return NO;
    long long owner = [PMSWValue(PMSWValue(profile, @"profileViewControllerUserContext"), @"userID") longLongValue];

    NSArray<PMSWItem *> *all = PMSWGather(timeline, owner);
    NSString *key = [NSString stringWithFormat:@"%lld:%lu", sid, (unsigned long)index];
    PMSWItem *start = nil;
    for (PMSWItem *it in all)
        if ([it.key isEqualToString:key]) {
            start = it;
            break;
        }
    PMSWLog([NSString stringWithFormat:@"tap %@ on %@ (owner %lld): %lu media, %@", key, NSStringFromClass(timeline.class), owner,
                                       (unsigned long)all.count, start ? @"found" : @"not listed"]);
    if (!start) return NO;

    UIViewController *top = PMSWTop(view);
    if (!top || [top isKindOfClass:PMSWViewer.class]) return NO;
    PMSWViewer *viewer = [[PMSWViewer alloc] initWithTimeline:timeline owner:owner all:all start:start];
    [viewer start:start];
    [top presentViewController:viewer animated:YES completion:nil];
    return YES;
}

%hook T1StatusPhotoVideoForwardView
// Every tap on a post's photos and videos ends here (_t1_imageTapAction and inlineMediaViewWasTapped:withEvent:
// call it with index 0), before X's delegate opens its viewer.
- (void)_t1_mediaTapActionAtIndex:(unsigned long long)index {
    BOOL opened = NO;
    @try {
        opened = PMSWOpen((T1StatusPhotoVideoForwardView *)self, (NSUInteger)index);
    } @catch (NSException *e) {
        PMSWLog([@"failed: " stringByAppendingString:e.reason ?: e.name]);
        opened = NO;
    }
    if (!opened) %orig;
}
%end
