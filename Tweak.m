#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#define PREFS [NSUserDefaults standardUserDefaults]
static NSString *const kKey = @"GT_APIKey";
static NSString *const kLang = @"GT_Lang";
static NSString *const kModel = @"GT_Model";
static NSString *const kOff = @"GT_Off";
static NSString *const kPrompted = @"GT_Prompted";
static NSString *const kCells = @"GT_TranslateCells";   // 포스터/목록 셀 안 글자도 번역할지
static NSString *const kExclude = @"GT_Exclude";        // 번역 제외 단어(쉼표 구분)

static char kAttrKey, kWinKey;

static NSMutableDictionary<NSString *, NSString *> *gCache;   // 원문 -> 번역문
static NSMutableSet<NSString *> *gValues;                     // 번역문 모음 (재번역 방지)
static NSMutableDictionary<NSString *, NSHashTable *> *gPending; // 원문 -> 대상 뷰(weak)
static NSMutableSet<NSString *> *gSent;                       // 요청 중인 원문
static BOOL gScheduled;
static NSDate *gBackoffUntil;
static NSString *gLastError;
static int gFails;
static NSSet<NSString *> *gExclude;

static void GTReloadExclude(void) {
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *w in [([PREFS stringForKey:kExclude] ?: @"") componentsSeparatedByString:@","]) {
        NSString *t = [[w stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
        if (t.length) [set addObject:t];
    }
    gExclude = set;
}

static NSString *const kSnapLock = @"GT_SnapLock";
static NSDictionary<NSString *, NSString *> *gSnap;
static NSSet<NSString *> *gSnapValues;

static void GTPublishSnapshot(void) {
    NSDictionary *c = [gCache copy];
    NSSet *v = [NSSet setWithArray:c.allValues];
    @synchronized (kSnapLock) { gSnap = c; gSnapValues = v; }
}

// 콘텐츠 목록(포스터 카드 등) 안에 있는 글자인지 확인
static BOOL GTInContent(id target) {
    if (![target isKindOfClass:UIView.class] || [PREFS boolForKey:kCells]) return NO;
    for (UIView *v = target; v; v = v.superview) {
        if ([v isKindOfClass:UICollectionViewCell.class]) return YES;
    }
    return NO;
}

#pragma mark - Helpers

static NSString *GTCachePath(void) {
    NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    return [lib stringByAppendingPathComponent:@"gemini_translate_cache.plist"];
}

static BOOL GTEnabled(void) {
    return ![PREFS boolForKey:kOff] && [[PREFS stringForKey:kKey] length] > 0;
}

static UIViewController *GTTopVC(void) {
    UIWindow *w = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class] && s.activationState == UISceneActivationStateForegroundActive) {
            for (UIWindow *x in ((UIWindowScene *)s).windows) {
                if (x.isKeyWindow) { w = x; break; }
            }
        }
    }
    UIViewController *vc = w.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

#pragma mark - Gemini

static void GTApply(id o, NSString *orig, NSString *tr) {
    if (GTInContent(o)) return;
    if ([o isKindOfClass:UILabel.class]) {
        UILabel *l = o;
        BOOL isAttr = [objc_getAssociatedObject(l, &kAttrKey) boolValue];
        if (isAttr && [l.attributedText.string isEqualToString:orig]) {
            NSMutableAttributedString *m = [l.attributedText mutableCopy];
            [m replaceCharactersInRange:NSMakeRange(0, m.length) withString:tr];
            l.attributedText = m;
        } else if ([l.text isEqualToString:orig]) {
            l.text = tr;
        }
    } else if ([o isKindOfClass:UIButton.class]) {
        UIButton *b = o;
        UIControlState states[] = {UIControlStateNormal, UIControlStateHighlighted, UIControlStateSelected, UIControlStateDisabled};
        for (int i = 0; i < 4; i++) {
            if ([[b titleForState:states[i]] isEqualToString:orig]) [b setTitle:tr forState:states[i]];
        }
    }
}

static void GTSchedule(void);

static NSMutableDictionary<NSString *, NSNumber *> *gTries;
static int gLookups;

static void GTFlush(void) {
    NSMutableArray<NSString *> *batch = [NSMutableArray array];
    for (NSString *k in gPending) {
        if ([gSent containsObject:k]) continue;
        [batch addObject:k];
        if (batch.count >= 100) break;
    }
    if (!batch.count) return;
    [gSent addObjectsFromArray:batch];

    NSString *key = [PREFS stringForKey:kKey];
    NSString *lang = [PREFS stringForKey:kLang] ?: @"Korean";
    NSString *model = [PREFS stringForKey:kModel] ?: @"gemini-2.5-flash";

    // 번호 -> 원문 형태로 보내서, 응답에서 일부가 빠져도 순서가 어긋나지 않게 함
    NSMutableDictionary *input = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < batch.count; i++) input[@(i).stringValue] = batch[i];
    NSData *inData = [NSJSONSerialization dataWithJSONObject:input options:0 error:nil];
    NSString *inStr = [[NSString alloc] initWithData:inData encoding:NSUTF8StringEncoding];
    NSString *prompt = [NSString stringWithFormat:
        @"Translate every value of the JSON object below (short app UI strings) into %@. "
        @"Keep placeholders (%%@, %%d, %%lld, {0}, $1), emoji, numbers, URLs and brand/proper names unchanged. "
        @"Return ONLY a JSON object with exactly the same keys, each mapped to its translation.\n%@", lang, inStr];

    NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent",
                        [model stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 60;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:key forHTTPHeaderField:@"x-goog-api-key"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
        @"contents": @[@{@"parts": @[@{@"text": prompt}]}],
        @"generationConfig": @{@"responseMimeType": @"application/json", @"temperature": @0}
    } options:0 error:nil];

    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [gSent minusSet:[NSSet setWithArray:batch]];

            NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
            NSString *raw = data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"") : @"";
            id j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *txt = nil;
            NSString *errMsg = err.localizedDescription;
            if ([j isKindOfClass:NSDictionary.class]) {
                txt = j[@"candidates"][0][@"content"][@"parts"][0][@"text"];
                if (j[@"error"][@"message"]) errMsg = j[@"error"][@"message"];
            }

            void (^backoff)(NSTimeInterval) = ^(NSTimeInterval wait) {
                gBackoffUntil = [NSDate dateWithTimeIntervalSinceNow:wait];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    gBackoffUntil = nil;
                    if (gPending.count) GTSchedule();
                });
            };

            // 1) 서버 과부하 / 한도 초과: 대기열 유지, 간격을 늘려 재시도 (하루 한도면 1시간 쉼)
            if (code == 429 || code == 500 || code == 503 || code == 504 || err != nil) {
                gLastError = errMsg ?: [NSString stringWithFormat:@"HTTP %ld", (long)code];
                gFails++;
                NSString *lowRaw = raw.lowercaseString;
                BOOL daily = [lowRaw containsString:@"perday"] || [lowRaw containsString:@"per day"];
                backoff(daily ? 3600.0 : MIN(8.0 * (1 << MIN(gFails - 1, 4)), 120.0));
                return;
            }
            // 2) 키/설정 오류: 재시도해도 소용없음 → 대기열 비우고 2분 쉼
            if (code == 400 || code == 401 || code == 403 || code == 404) {
                gLastError = errMsg ?: [NSString stringWithFormat:@"HTTP %ld", (long)code];
                for (NSString *k in batch) [gPending removeObjectForKey:k];
                backoff(120);
                return;
            }

            // 3) 정상 응답: 빠진 항목이 있어도 받은 것만 적용
            id res = txt ? [NSJSONSerialization JSONObjectWithData:[txt dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
            NSUInteger got = 0;
            for (NSUInteger i = 0; i < batch.count; i++) {
                NSString *orig = batch[i];
                id v = [res isKindOfClass:NSDictionary.class] ? res[@(i).stringValue] : nil;
                if ([v isKindOfClass:NSString.class] && [(NSString *)v length]) {
                    NSString *tr = v;
                    gCache[orig] = tr;
                    if (![tr isEqualToString:orig]) [gValues addObject:tr];
                    for (id o in [gPending[orig] allObjects]) GTApply(o, orig, tr);
                    [gPending removeObjectForKey:orig];
                    [gTries removeObjectForKey:orig];
                    got++;
                } else {
                    // 두 번 연속 빠지면 원문 그대로 저장해서 무한 재요청 방지
                    int n = [gTries[orig] intValue] + 1;
                    gTries[orig] = @(n);
                    if (n >= 2) { gCache[orig] = orig; [gPending removeObjectForKey:orig]; }
                }
            }
            GTPublishSnapshot();
            [gCache writeToFile:GTCachePath() atomically:YES];
            if (got == 0) {
                gLastError = errMsg ?: @"응답 형식 오류";
                backoff(15);
            } else {
                gLastError = nil; gFails = 0;
                if (gPending.count) GTSchedule();
            }
        });
    }] resume];
}

static void GTSchedule(void) {
    if (gScheduled) return;
    gScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gScheduled = NO;
        GTFlush();
    });
}

static NSString *GTTranslate(NSString *text, id target) {
    if (!text.length || text.length > 400 || ![NSThread isMainThread] || !GTEnabled()) return text;
    if ([gValues containsObject:text]) return text;
    if (GTInContent(target)) return text;
    if ([gExclude containsObject:text.lowercaseString]) return text;
    NSString *hit = gCache[text];
    if (hit) return hit;
    if (gBackoffUntil && [gBackoffUntil timeIntervalSinceNow] > 0) return text;
    if ([text rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location == NSNotFound) return text;
    if ([text hasPrefix:@"http"]) return text;
    NSHashTable *t = gPending[text];
    if (!t) { t = [NSHashTable weakObjectsHashTable]; gPending[text] = t; }
    if (target) [t addObject:target];
    GTSchedule();
    return text;
}

static NSString *const kSeed[] = {
    @"Best match",
    @"New Episode",
    @"Coming Soon",
    @"Recently Added",
    @"Not seen",
    @"Your files",
    @"Watch your Wrapped",
    @"Popular with Kids",
    @"Animated Adventures",
    @"Family Film Night",
    @"Classics for Kids",
    @"Only on StreamFlix",
    @"Blockbuster Films",
    @"Action & Adventure",
    @"Sci-Fi & Fantasy",
    @"Bingeworthy Series",
    @"Today's Top Picks for You",
    @"Top 10 Series in the UK Today",
    @"New on StreamFlix",
    @"Top 10 Films in the UK Today",
    @"Perfect Popcorn Films",
    @"Hooked from the First Episode",
    @"Supernatural Series",
    @"Hollywood Action Films",
    @"Criminal Investigation Drama Series",
    @"Korean TV Dramas",
    @"Everyone's Watching",
    @"Spanish (Latin America)",
    @"Turn on autoplay for the next episode",
    @"Turn off autoplay for the next episode",
    @"Turn on autoplaying previews",
    @"Turn off autoplaying previews",
    @"Skip intros automatically",
    @"Stop skipping intros",
    @"Skip recaps automatically",
    @"Stop skipping recaps",
    @"Skip credits to the next episode",
    @"Stop skipping credits",
    @"Turn on dialogue boost",
    @"Turn off dialogue boost",
    @"Blur unwatched episodes",
    @"Stop blurring unwatched episodes",
    @"Start anime in the English dub",
    @"Start anime in Japanese with subtitles",
    @"That doesn't look like a .zip file.",
    @"Matches & Events",
    @"Recently Watched",
    @"Today's Schedule",
    @"Popular Channels",
    @"Highest quality, uses the most data",
    @"Adjusts to your connection",
    @"Portuguese (Brazil)",
    @"The film you asked about is now on StreamFlix. Watch it now.",
    @"The series you asked about is now on StreamFlix. Start watching.",
    @"Hasn't joined yet",
    @"You've all finished it together",
    @"Can't reach StreamFlix right now. Check your connection and try again.",
    @"Something went wrong. Please try again.",
    @"This trailer isn't available right now.",
    @"Can't load sign in",
    @"You're signed in",
    @"Allow camera access to scan",
    @"Sign in on a TV or computer",
    @"Unlimited films, series and more",
    @"Watch anywhere. Free for everyone with an invite.",
    @"Download and watch offline",
    @"Always have something to watch offline.",
    @"Watch with friends",
    @"Start a watch party and stay perfectly in sync.",
    @"Play games together",
    @"Contradictory frame constraints specified.",
    @"Removed from My List",
    @"Added to My List",
    @"Couldn't load Clips",
    @"Reminder removed",
    @"We'll remind you when it's out",
    @"Couldn't load this title. Pull down to close and try again.",
    @"No trailers available.",
    @"We'll tell you when new episodes drop",
    @"We'll tell you when it's on StreamFlix",
    @"Preparing download",
    @"Post-credits scene",
    @"Mid-credits scene",
    @"More Like This",
    @"Trailers & More",
    @"Nothing to download from this copy. Try another.",
    @"Best the stream offers, up to Full HD",
    @"Movies and series that you download appear here.",
    @"Find Something to Download",
    @"Trying the download again",
    @"That download went missing, so it's downloading again.",
    @"Add series and films to your list so you can easily find them later.",
    @"Looking for devices nearby",
    @"Still can't reach StreamFlix",
    @"Only your downloads are available.",
    @"Couldn't connect that account. Please try again.",
    @"Link my own Febbox instead",
    @"Couldn't set that up. Please try again.",
    @"Add my account to the pool",
    @"Couldn't update your account. Please try again.",
    @"Paste a token instead",
    @"Hide manual entry",
    @"Sign in to Febbox",
    @"Connect your Febbox account",
    @"Link another Febbox account",
    @"Join the shared Febbox pool",
    @"What Should I Watch?",
    @"What do you want to watch?",
    @"What do you want to ask Flixy?",
    @"Play on StreamFlix",
    @"Trying another source",
    @"That was your last message for now.",
    @"Ask Flixy anything",
    @"Pick a film for tonight",
    @"Something like what I'm watching",
    @"What's live right now?",
    @"Nothing will play",
    @"Turn on English subtitles",
    @"Make the subtitles bigger",
    @"It keeps buffering",
    @"Sleep timer for 30 minutes",
    @"Watching Together",
    @"Stats & Passport",
    @"Flixy is thinking",
    @"Couldn't do that. Try again later.",
    @"That's not on right now.",
    @"Remove from My List",
    @"Couldn't open that file.",
    @"Nothing to import in that file.",
    @"Waiting for you to approve",
    @"Sign in with a code",
    @"The Trakt code expired. Try again.",
    @"Trakt access was declined.",
    @"The TV guide isn",
    @"No guide for the channels yet.",
    @"Previous channel",
    @"Switch feeds automatically",
    @"Stays on this feed and reloads it",
    @"Moves to another feed when this one stalls",
    @"This isn",
    @"Trying again every minute.",
    @"Pick something else from Live.",
    @"Nothing on here right now. Check back soon.",
    @"Live TV isn",
    @"Search matches, teams, channels",
    @"New email address",
    @"Scan to sign in on a TV or computer",
    @"Continue Watching",
    @"Series & Films You've Liked",
    @"Delete all downloads?",
    @"Reset to Defaults",
    @"Used by StreamFlix",
    @"Delete All Downloads",
    @"Subtitles on by default",
    @"Switch live feeds automatically",
    @"You'll stream on your own accounts instead.",
    @"Manage account on the web",
    @"Watching on your inviter's Febbox",
    @"Link my own account",
    @"Your own Febbox accounts",
    @"Add to shared pool",
    @"Add another account",
    @"You haven't linked a Febbox account of your own.",
    @"Join a Watch Party",
    @"Sign out of StreamFlix?",
    @"Enter the 6-character code from the invite.",
    @"Party code or link",
    @"That isn't a valid party code.",
    @"That party has ended or the code is wrong.",
    @"It'll leave StreamFlix and the shared pool.",
    @"Top 10 Series",
    @"Top 10 Films",
    @"New & coming soon",
    @"A series you follow",
    @"A title you asked about",
    @"Import your history",
    @"Bring your ratings and watch history from Trakt, Letterboxd or IMDb.",
    @"Swipe through titles",
    @"Faces you keep picking",
    @"What you're into",
    @"Just getting started",
    @"Getting to know you",
    @"Pretty good read",
    @"That's the deck for now.",
    @"See your taste profile",
    @"Sign in faster with a passkey",
    @"Next time, just use Face ID. No codes to type.",
    @"No cast details for this one.",
    @"Say something",
    @"Only I can control",
    @"Guests watch along without pausing or skipping.",
    @"Share invite link",
    @"Start a Watch Party",
    @"This download can't be played. Delete it and download it again.",
    @"No playable sources found",
    @"Subtitles synced to the audio",
    @"Subtitles already in sync",
    @"This video can't be played right now. Please try again later.",
    @"Video wouldn't play",
    @"Pausing at the end",
    @"Pausing at the end of this episode",
    @"No subtitles for this one yet",
    @"Subtitles on until you catch up",
    @"That isn't a subtitle file we can read (SRT, VTT or ASS)",
    @"Still off? Nudge them. Remembered for this title.",
    @"Off. Subtitles play as they came.",
    @"Not available for this video.",
    @"Matched to the audio",
    @"Matched to the audio. These were already in sync.",
    @"Listening to the audio",
    @"Checking the audio",
    @"Turns on when you pick subtitles.",
    @"Fades out, pauses and saves your spot.",
    @"Clear of the Dynamic Island",
    @"Scales wide video to fit beside the island or notch",
    @"Quieter bangs, clearer voices",
    @"What did they say?",
    @"Content heads-up",
    @"Warnings from DoesTheDogDie, and a skip before sensitive scenes",
    @"Report a Problem",
    @"Thanks for letting us know",
    @"Looking for subtitles",
    @"Add a subtitle file",
    @"The watch party has ended",
    @"Audio & Subtitles",
    @"Play on another screen",
    @"Picture is blurry",
    @"Video is freezing or buffering",
    @"Video won't play",
    @"Sound is out of sync",
    @"Subtitles are out of sync",
    @"Subtitles are missing",
    @"Paused by sleep timer",
    @"Tap to keep watching",
    @"Stay for the credits",
    @"That font file couldn't be used. Try a .ttf or .otf",
    @"Add your own subtitle files",
    @"A dark box behind the words, easiest to read on bright scenes",
    @"Use your own font file",
    @"Use a different font file",
    @"The quick brown fox jumps over the lazy dog.",
    @"Couldn't reach the audio",
    @"Couldn't match these subtitles to the audio",
    @"Not enough speech to match",
    @"Auto-sync isn't available for this language yet",
    @"Delete this profile?",
    @"This profile's history, ratings and My List will be gone for good.",
    @"Share with friends",
    @"Friends see what you like and are watching.",
    @"Japanese with subtitles",
    @"How anime starts playing. You can still switch language in the player.",
    @"Jump past opening titles automatically.",
    @"Go straight to the next episode when the credits start.",
    @"Quieter bangs, clearer voices (where the video allows it).",
    @"Only see titles for children.",
    @"Autoplay next episode",
    @"Play the next episode automatically on all devices.",
    @"Autoplay previews",
    @"Play previews while browsing.",
    @"Lock this profile",
    @"Change or remove PIN",
    @"Type the current PIN, then tap Remove Lock.",
    @"That PIN isn't right.",
    @"Choose your profile",
    @"Profile Lock is ON",
    @"Profile Lock is on.",
    @"Enter your PIN to access this profile.",
    @"Results show on the TV as you type.",
    @"Search on the TV",
    @"Close the keyboard",
    @"Rename this screen",
    @"Titles, people, genres",
    @"Watch here instead",
    @"Use this phone as the remote",
    @"Where do you want to watch?",
    @"Sign in a TV or computer",
    @"Scan the QR code on its sign-in page",
    @"Watch on this phone",
    @"Looking for TVs and computers",
    @"Choose where StreamFlix plays",
    @"Use phone as remote?",
    @"Couldn't rename it",
    @"Check your connection and try again.",
    @"StreamFlix screens",
    @"Voice search isn't available right now.",
    @"Couldn't use the microphone.",
    @"Recommended series & films",
    @"Oh darn. We don't have that.",
    @"Try searching for another film, series, actor or genre.",
    @"Search series, films, games",
    @"Add a friend by their @handle, then come back to Blend.",
    @"Blend with a friend",
    @"Couldn't make that Blend.",
    @"Keeps their activity private",
    @"This Blend was removed, or you're no longer friends.",
    @"Friends are watching",
    @"Find people by @handle or name",
    @"Something went wrong.",
    @"Couldn't send that request.",
    @"Friend request sent to @",
    @"You're now friends with @",
    @"Friends can find you by this handle or your profile name.",
    @"Add me on StreamFlix: @",
    @"No one found. Try their exact @handle.",
    @"No friends yet. Search above to add someone.",
    @"Share your Febbox",
    @"The invite ladder",
    @"Link a working Febbox account of your own first.",
    @"Let people I invite watch on my Febbox",
    @"Bring your people into the club",
    @"Join me on StreamFlix",
    @"Share your invite link",
    @"Invite link copied",
    @"Your idea, in a line",
    @"Show two subtitle languages at once",
    @"Tell us more (optional)",
    @"What happened, and how can we see it?",
    @"Subtitles drift out of sync",
    @"Vote on ideas from other members",
    @"Thanks! Your idea is up for votes.",
    @"Thanks! We'll look into it.",
    @"Ideas go on the public board, where other members can vote for them.",
    @"You nudged them recently.",
    @"Watching together",
    @"Open a series and tap Together to pick a friend.",
    @"Who with? (up to 3)",
    @"Leave the shared watch?",
    @"Episodes won't be locked for you any more.",
    @"You nudged them recently",
    @"Couldn't load your stats. Try again in a moment.",
    @"Show on my profile",
    @"Friends see your stats and passport on your profile.",
    @"Finish What You Started",
    @"Stamping your passport",
    @"Nothing watched yet. Your stats fill in as you watch.",
    @"Favourite genres",
    @"Everyone on StreamFlix",
    @"Most watched this week",
    @"Updated every hour.",
    @"Video is members only",
    @"Video is private",
    @"Can't extract video from livestream",
    @"Video age restricted",
    @"Video unavailable",
    @"Failed to encode output as UTF-8",
    @"Failed to convert JavaScript result to string",
    @"JavaScript evaluation failed",
    @"Failed to create JavaScript context",
    @"Fatal error",
    @"Down-casted Array element failed to match the target type",
    @"NSArray element failed to match the Swift Array Element type",
    @"Video is a live stream",
    @"This is a private video",
    @"This video is private",
    @"Join this channel to get access to members-only content",
    @"War & Politics",
    @"Download failed",
    @"Spanish (Spain)",
    @"Google Chrome",
    @"Sports Channels",
    @"My StreamFlix",
    @"My List",
    @"New & Hot",
    @"Nearby Devices",
    @"App Settings",
    @"Import History",
    @"Invite Friends",
    @"Send Feedback",
    @"No sound",
    @"Wrong language",
    @"Wrong subtitles",
    @"English dub",
    @"Skip intros",
    @"Skip recaps",
    @"Skip credits",
    @"Dialogue boost",
    @"Under review",
    @"In progress",
    @"Not planned",
    @"X ih",
    @"About",
    @"Account",
    @"Active",
    @"Add Profile",
    @"Anime",
    @"Anime Series",
    @"Ask Flixe",
    @"Ask Flixy",
    @"Audio",
    @"Auto-sync",
    @"Avatar frame",
    @"BIGGEST BINGE",
    @"Back to Browse",
    @"Background box",
    @"Blend",
    @"Blend not found",
    @"Blends",
    @"CGFloat",
    @"Can't Blend",
    @"Can't join",
    @"Cancel",
    @"Cancel Download",
    @"Cartoons",
    @"Categories",
    @"Categorigories",
    @"Change Email",
    @"Channels",
    @"Checked",
    @"Clear search",
    @"Clips",
    @"Close",
    @"Close search",
    @"Colour",
    @"Comedies",
    @"Coming Series",
    @"Coming Us",
    @"Completed",
    @"Confirm",
    @"Connect",
    @"Connected",
    @"Continue",
    @"Copy code",
    @"Copy link",
    @"Create Account",
    @"Create passkey",
    @"Creator",
    @"Crowd-pleasers",
    @"Data sav",
    @"Decades",
    @"Decline",
    @"Delete",
    @"Delete Download",
    @"Delete Profile",
    @"Details",
    @"Developer",
    @"Dialogue",
    @"Dialogue:",
    @"Director",
    @"Disconnect",
    @"Disconnected",
    @"Documentaries",
    @"Download",
    @"Download S",
    @"Downloadbm",
    @"Downloaded",
    @"Downloads",
    @"Dropped",
    @"Earned",
    @"Edit Profile",
    @"Email",
    @"End of eovie",
    @"End of episode",
    @"End party",
    @"Ended",
    @"Epis",
    @"Episode",
    @"Episodes",
    @"Episodes & Info",
    @"Episodes & More",
    @"Episodese This",
    @"Exciting",
    @"Expired",
    @"Family Films",
    @"Faster to load",
    @"Feedback",
    @"Feeds",
    @"Films",
    @"Find friends",
    @"Flixy",
    @"Follow",
    @"Following",
    @"Friends",
    @"From t",
    @"From the team",
    @"Get Started",
    @"Hidden Gres",
    @"I like this",
    @"In pool",
    @"Invite",
    @"Invite friends",
    @"Invited",
    @"Japanese",
    @"Keep swiping",
    @"Kids profile",
    @"Kids' Series",
    @"Known for",
    @"Last 12 months",
    @"Later",
    @"Laugh Out Loud",
    @"Leave",
    @"Leave Blend",
    @"Leave party",
    @"Library",
    @"Live Now",
    @"Living room TV",
    @"Location",
    @"Love this!",
    @"Magical Worlds",
    @"Manage Profiles",
    @"Manage profiles",
    @"Match tastes",
    @"Maturity rating",
    @"Member since",
    @"Membership",
    @"More Lik",
    @"More Lik & More",
    @"More Sports",
    @"Most watched",
    @"My L",
    @"My Library",
    @"My Lis",
    @"Nearby",
    @"Nearby devices",
    @"New Arrival",
    @"New chat",
    @"Next Episode",
    @"Next channel",
    @"No friends yet",
    @"No profile",
    @"No source found",
    @"No sources",
    @"No sourcio",
    @"No thanks",
    @"Not Now",
    @"Not connected",
    @"Not for me",
    @"Not now",
    @"Not plane",
    @"Nothing yet",
    @"Notifications",
    @"Novel",
    @"Nudge",
    @"On-Hol",
    @"On-Hold",
    @"Open Blend",
    @"Open Settings",
    @"Open details",
    @"Orig",
    @"Origin",
    @"Original",
    @"Passkey saved",
    @"Passport",
    @"Pause",
    @"Paused",
    @"Plan to Watch",
    @"Plan to d",
    @"Play",
    @"Play Series",
    @"Play There",
    @"Play a Title",
    @"Playback",
    @"Playback Error",
    @"Playin",
    @"Playing",
    @"Post idea",
    @"Privacy",
    @"Profile Lock",
    @"Profile name",
    @"Profiles",
    @"Quality",
    @"Question",
    @"Rating",
    @"Re-check now",
    @"Ready",
    @"Received",
    @"Reconnect",
    @"Refe",
    @"Remind Me",
    @"Reminder Set",
    @"Remote",
    @"Remove",
    @"Remove From Row",
    @"Remove Lock",
    @"Remove friend",
    @"Remove it",
    @"Requested",
    @"Resend code",
    @"Reset",
    @"Results",
    @"Resume",
    @"Retry",
    @"Romantic Films",
    @"Save PIN",
    @"Save Servers",
    @"Scan Again",
    @"Sci-Fi Films",
    @"Screen",
    @"Screen Locked",
    @"Search",
    @"Search by voice",
    @"Seas",
    @"Season",
    @"See All",
    @"Send bug report",
    @"Sent requests",
    @"Seri",
    @"Series",
    @"Series & Films",
    @"Service Status",
    @"Settings",
    @"Share",
    @"Sign In",
    @"Sign Out",
    @"Sign out",
    @"Skip Intro",
    @"Skip for now",
    @"Skip scene",
    @"Sleep Timer",
    @"Sleep timer",
    @"Sleep timer off",
    @"Smart Downloads",
    @"Someone",
    @"Spor",
    @"Standarder",
    @"Standardt",
    @"Start",
    @"Start from",
    @"Start watching",
    @"Stats",
    @"Stop listening",
    @"Story",
    @"StreamFlix AI",
    @"Submit",
    @"Subtitle Style",
    @"Subtitle Timing",
    @"Subtitle timing",
    @"Subtitlel",
    @"Subtitles",
    @"Swipe instead",
    @"TV Channels",
    @"TV Guide",
    @"Tap to unlock",
    @"Taste profile",
    @"Teaser",
    @"The host",
    @"They have it",
    @"Title",
    @"To watch",
    @"Today",
    @"Top 10 Feries",
    @"Top 10 Silms",
    @"Traffic today",
    @"Trailer",
    @"Try Again",
    @"Try again",
    @"Type a search",
    @"Ultra HD",
    @"Unfollowed",
    @"Update",
    @"Video Playback",
    @"Video Quality",
    @"Volume down",
    @"Volume up",
    @"Watch",
    @"Watch Credits",
    @"Watch Live",
    @"Watch Party",
    @"Watch Passport",
    @"Watch Together",
    @"Watch on",
    @"Watch pa",
    @"Watch party",
    @"Watch together",
    @"Watching",
    @"Watchingcle",
    @"Watchingd",
    @"Watchingtely",
    @"Website",
    @"What is it?",
    @"What's wrong?",
    @"When you watch",
    @"Who joined",
    @"Who's in this?",
    @"Who's watching?",
    @"Wi-Fi Only",
    @"Writer",
    @"Yes, sign in",
    @"You're offline",
    @"Your",
    @"Your Blends",
    @"Your Next Watch",
    @"Your Passport",
    @"Your Rating",
    @"Your Stats",
    @"Your Wrapped",
    @"Your badges",
    @"Your downloads",
    @"Your handle",
    @"Your inviter",
    @"Your pick",
    @"Yours"
};

// 메인 스레드 전용: 번역 대기열에 추가 (대상 뷰 없음)
static void GTEnqueue(NSString *text) {
    if (gCache[text] || gPending[text] || [gSent containsObject:text]) return;
    if (gBackoffUntil && [gBackoffUntil timeIntervalSinceNow] > 0) return;
    gPending[text] = [NSHashTable weakObjectsHashTable];
    GTSchedule();
}

// 앱에 들어 있는 UI 문구 후보를 미리 한꺼번에 번역
static void GTSeed(void) {
    if (!GTEnabled()) return;
    for (NSUInteger i = 0; i < sizeof(kSeed) / sizeof(kSeed[0]); i++) GTEnqueue(kSeed[i]);
}

// 어느 스레드에서든 호출됨 (SwiftUI Text 등이 번들 문자열 조회를 거칠 때)
static NSString *GTBundleTranslate(NSString *text) {
    gLookups++;
    if (!text.length || text.length > 400 || !GTEnabled()) return text;
    static NSCharacterSet *ascii; static dispatch_once_t once;
    dispatch_once(&once, ^{ ascii = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"]; });
    if ([text rangeOfCharacterFromSet:ascii].location == NSNotFound) return text;
    if ([text rangeOfString:@"_"].location != NSNotFound || [text rangeOfString:@"://"].location != NSNotFound) return text;
    if ([text rangeOfString:@" "].location == NSNotFound &&
        [NSCharacterSet.lowercaseLetterCharacterSet characterIsMember:[text characterAtIndex:0]]) return text; // 식별자로 보이는 것
    if ([gExclude containsObject:text.lowercaseString]) return text;
    NSString *hit; BOOL isValue;
    @synchronized (kSnapLock) { hit = gSnap[text]; isValue = [gSnapValues containsObject:text]; }
    if (hit) return hit;
    if (isValue) return text;
    dispatch_async(dispatch_get_main_queue(), ^{ GTEnqueue(text); });
    return text;
}

#pragma mark - Settings UI

@interface GTHandler : NSObject
+ (instancetype)shared;
- (void)longPress:(UILongPressGestureRecognizer *)g;
- (void)showSettings;
@end

@implementation GTHandler
+ (instancetype)shared {
    static GTHandler *h; static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [GTHandler new]; });
    return h;
}
- (void)longPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) [self showSettings];
}
- (void)showSettings {
    UIViewController *top = GTTopVC();
    if (!top || [top isKindOfClass:UIAlertController.class]) return;

    NSString *stat = [NSString stringWithFormat:@"캐시 %lu개 · 대기 %lu개 · 번들 조회 %d회", (unsigned long)gCache.count, (unsigned long)gPending.count, gLookups];
    NSString *msg = gLastError ? [NSString stringWithFormat:@"마지막 오류: %@\n%@", gLastError, stat]
                               : [stat stringByAppendingString:@"\n(세 손가락으로 1초 길게 누르면 다시 열려요)"];
    BOOL cellsOn = [PREFS boolForKey:kCells];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Gemini 번역 설정" message:msg preferredStyle:UIAlertControllerStyleAlert];

    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Gemini API 키";
        tf.text = [PREFS stringForKey:kKey];
        tf.secureTextEntry = YES;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"번역할 언어 (예: Korean)";
        tf.text = [PREFS stringForKey:kLang] ?: @"Korean";
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"모델 (예: gemini-2.5-flash)";
        tf.text = [PREFS stringForKey:kModel] ?: @"gemini-2.5-flash";
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];

    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"번역 제외 단어 (쉼표로 구분)";
        tf.text = [PREFS stringForKey:kExclude];
    }];

    [a addAction:[UIAlertAction actionWithTitle:@"저장" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        NSString *k = [a.textFields[0].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *l = [a.textFields[1].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *m = [a.textFields[2].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!l.length) l = @"Korean";
        if (!m.length) m = @"gemini-2.5-flash";
        if (![l isEqualToString:([PREFS stringForKey:kLang] ?: @"Korean")]) {
            [gCache removeAllObjects]; [gValues removeAllObjects]; GTPublishSnapshot();
            [[NSFileManager defaultManager] removeItemAtPath:GTCachePath() error:nil];
        }
        [PREFS setObject:k forKey:kKey];
        [PREFS setObject:l forKey:kLang];
        [PREFS setObject:m forKey:kModel];
        [PREFS setObject:a.textFields[3].text forKey:kExclude];
        GTReloadExclude();
        [PREFS setBool:NO forKey:kOff];
        dispatch_async(dispatch_get_main_queue(), ^{ GTSeed(); });
        gBackoffUntil = nil; gLastError = nil;
    }]];
    BOOL off = [PREFS boolForKey:kOff];
    [a addAction:[UIAlertAction actionWithTitle:off ? @"번역 켜기" : @"번역 끄기" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [PREFS setBool:!off forKey:kOff];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:cellsOn ? @"목록 안 글자 번역 끄기 (제목 보호)" : @"목록 안 글자도 번역 켜기" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [PREFS setBool:!cellsOn forKey:kCells];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"캐시 삭제" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [gCache removeAllObjects]; [gValues removeAllObjects]; GTPublishSnapshot();
        [[NSFileManager defaultManager] removeItemAtPath:GTCachePath() error:nil];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:a animated:YES completion:nil];
}
@end

#pragma mark - Hooks (ObjC 런타임 직접 교체 - Substrate 불필요)

static void (*orig_setText)(UILabel *, SEL, NSString *);
static void new_setText(UILabel *self, SEL _cmd, NSString *text) {
    objc_setAssociatedObject(self, &kAttrKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    orig_setText(self, _cmd, GTTranslate(text, self));
}

static void (*orig_setAttr)(UILabel *, SEL, NSAttributedString *);
static void new_setAttr(UILabel *self, SEL _cmd, NSAttributedString *t) {
    if (t.length) {
        NSString *tr = GTTranslate(t.string, self);
        if (![tr isEqualToString:t.string]) {
            NSMutableAttributedString *m = [t mutableCopy];
            [m replaceCharactersInRange:NSMakeRange(0, m.length) withString:tr];
            t = m;
        }
    }
    objc_setAssociatedObject(self, &kAttrKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    orig_setAttr(self, _cmd, t);
}

static void (*orig_setTitle)(UIButton *, SEL, NSString *, UIControlState);
static void new_setTitle(UIButton *self, SEL _cmd, NSString *title, UIControlState state) {
    orig_setTitle(self, _cmd, GTTranslate(title, self), state);
}

static void (*orig_becomeKey)(UIWindow *, SEL);
static void new_becomeKey(UIWindow *self, SEL _cmd) {
    orig_becomeKey(self, _cmd);
    if (!objc_getAssociatedObject(self, &kWinKey)) {
        UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:[GTHandler shared] action:@selector(longPress:)];
        g.numberOfTouchesRequired = 3;
        g.minimumPressDuration = 1.0;
        g.cancelsTouchesInView = NO;
        [self addGestureRecognizer:g];
        objc_setAssociatedObject(self, &kWinKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static NSString *(*orig_lsfk)(NSBundle *, SEL, NSString *, NSString *, NSString *);
static NSString *new_lsfk(NSBundle *self, SEL _cmd, NSString *key, NSString *value, NSString *table) {
    NSString *r = orig_lsfk(self, _cmd, key, value, table);
    return (self == NSBundle.mainBundle) ? GTBundleTranslate(r) : r;
}

static NSString *(*orig_lsfk2)(NSBundle *, SEL, NSString *, NSString *, NSString *, id);
static NSString *new_lsfk2(NSBundle *self, SEL _cmd, NSString *key, NSString *value, NSString *table, id loc) {
    NSString *r = orig_lsfk2(self, _cmd, key, value, table, loc);
    return (self == NSBundle.mainBundle) ? GTBundleTranslate(r) : r;
}

static void GTSwizzle(Class c, SEL sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(c, sel);
    if (m) *orig = method_setImplementation(m, imp);
}

__attribute__((constructor)) static void GTInit(void) {
    GTSwizzle(UILabel.class, @selector(setText:), (IMP)new_setText, (IMP *)&orig_setText);
    GTSwizzle(UILabel.class, @selector(setAttributedText:), (IMP)new_setAttr, (IMP *)&orig_setAttr);
    GTSwizzle(UIButton.class, @selector(setTitle:forState:), (IMP)new_setTitle, (IMP *)&orig_setTitle);
    GTSwizzle(NSBundle.class, @selector(localizedStringForKey:value:table:), (IMP)new_lsfk, (IMP *)&orig_lsfk);
    GTSwizzle(NSBundle.class, NSSelectorFromString(@"localizedStringForKey:value:table:localizations:"), (IMP)new_lsfk2, (IMP *)&orig_lsfk2);
    GTSwizzle(UIWindow.class, @selector(becomeKeyWindow), (IMP)new_becomeKey, (IMP *)&orig_becomeKey);

    gCache = [NSMutableDictionary dictionaryWithContentsOfFile:GTCachePath()] ?: [NSMutableDictionary new];
    gValues = [NSMutableSet setWithArray:gCache.allValues];
    GTReloadExclude();
    GTPublishSnapshot();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ GTSeed(); });
    gPending = [NSMutableDictionary new];
    gTries = [NSMutableDictionary new];
    gSent = [NSMutableSet new];

    // 키가 없으면 첫 실행 때 설정창 자동으로 띄우기
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if (![[PREFS stringForKey:kKey] length] && ![PREFS boolForKey:kPrompted]) {
            [PREFS setBool:YES forKey:kPrompted];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [[GTHandler shared] showSettings];
            });
        }
    }];
}
