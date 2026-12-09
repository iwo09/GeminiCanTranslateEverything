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
static NSSet<NSString *> *gExclude;

static void GTReloadExclude(void) {
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *w in [([PREFS stringForKey:kExclude] ?: @"") componentsSeparatedByString:@","]) {
        NSString *t = [[w stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
        if (t.length) [set addObject:t];
    }
    gExclude = set;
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

static void GTFlush(void) {
    NSMutableArray<NSString *> *batch = [NSMutableArray array];
    for (NSString *k in gPending) {
        if ([gSent containsObject:k]) continue;
        [batch addObject:k];
        if (batch.count >= 40) break;
    }
    if (!batch.count) return;
    [gSent addObjectsFromArray:batch];

    NSString *key = [PREFS stringForKey:kKey];
    NSString *lang = [PREFS stringForKey:kLang] ?: @"Korean";
    NSString *model = [PREFS stringForKey:kModel] ?: @"gemini-2.5-flash";

    NSData *arr = [NSJSONSerialization dataWithJSONObject:batch options:0 error:nil];
    NSString *arrStr = [[NSString alloc] initWithData:arr encoding:NSUTF8StringEncoding];
    NSString *prompt = [NSString stringWithFormat:
        @"Translate each UI string in the JSON array below into %@. "
        @"Keep placeholders (%%@, %%d, {0}, $1), emoji, numbers, URLs and brand/proper names unchanged. "
        @"Return ONLY a JSON array of strings with exactly the same length and order.\n%@", lang, arrStr];

    NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent",
                        [model stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 30;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:key forHTTPHeaderField:@"x-goog-api-key"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
        @"contents": @[@{@"parts": @[@{@"text": prompt}]}],
        @"generationConfig": @{@"responseMimeType": @"application/json", @"temperature": @0}
    } options:0 error:nil];

    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [gSent minusSet:[NSSet setWithArray:batch]];
            id j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *txt = nil;
            NSString *errMsg = err.localizedDescription;
            if ([j isKindOfClass:NSDictionary.class]) {
                txt = j[@"candidates"][0][@"content"][@"parts"][0][@"text"];
                if (j[@"error"][@"message"]) errMsg = j[@"error"][@"message"];
            }
            id res = txt ? [NSJSONSerialization JSONObjectWithData:[txt dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;

            if (![res isKindOfClass:NSArray.class] || [(NSArray *)res count] != batch.count) {
                gLastError = errMsg ?: @"응답 형식 오류";
                gBackoffUntil = [NSDate dateWithTimeIntervalSinceNow:30];
                for (NSString *k in batch) [gPending removeObjectForKey:k];
                return;
            }
            gLastError = nil;
            for (NSUInteger i = 0; i < batch.count; i++) {
                NSString *orig = batch[i];
                NSString *tr = res[i];
                if (![tr isKindOfClass:NSString.class] || !tr.length) tr = orig;
                gCache[orig] = tr;
                if (![tr isEqualToString:orig]) [gValues addObject:tr];
                for (id o in [gPending[orig] allObjects]) GTApply(o, orig, tr);
                [gPending removeObjectForKey:orig];
            }
            [gCache writeToFile:GTCachePath() atomically:YES];
            if (gPending.count) GTSchedule();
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
    [t addObject:target];
    GTSchedule();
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

    NSString *msg = gLastError ? [@"마지막 오류: " stringByAppendingString:gLastError]
                               : @"API 키는 aistudio.google.com 에서 발급받을 수 있어요.\n(화면을 세 손가락으로 1초 길게 누르면 다시 열려요)";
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
            [gCache removeAllObjects]; [gValues removeAllObjects];
            [[NSFileManager defaultManager] removeItemAtPath:GTCachePath() error:nil];
        }
        [PREFS setObject:k forKey:kKey];
        [PREFS setObject:l forKey:kLang];
        [PREFS setObject:m forKey:kModel];
        [PREFS setObject:a.textFields[3].text forKey:kExclude];
        GTReloadExclude();
        [PREFS setBool:NO forKey:kOff];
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
        [gCache removeAllObjects]; [gValues removeAllObjects];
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

static void GTSwizzle(Class c, SEL sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(c, sel);
    if (m) *orig = method_setImplementation(m, imp);
}

__attribute__((constructor)) static void GTInit(void) {
    GTSwizzle(UILabel.class, @selector(setText:), (IMP)new_setText, (IMP *)&orig_setText);
    GTSwizzle(UILabel.class, @selector(setAttributedText:), (IMP)new_setAttr, (IMP *)&orig_setAttr);
    GTSwizzle(UIButton.class, @selector(setTitle:forState:), (IMP)new_setTitle, (IMP *)&orig_setTitle);
    GTSwizzle(UIWindow.class, @selector(becomeKeyWindow), (IMP)new_becomeKey, (IMP *)&orig_becomeKey);

    gCache = [NSMutableDictionary dictionaryWithContentsOfFile:GTCachePath()] ?: [NSMutableDictionary new];
    gValues = [NSMutableSet setWithArray:gCache.allValues];
    GTReloadExclude();
    gPending = [NSMutableDictionary new];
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
