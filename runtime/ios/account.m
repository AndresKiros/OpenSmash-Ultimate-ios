/* The OpenSmash account on iOS: what the launcher (OpenSmash.Core/Account.cs, OnlinePass.cs) does on a computer, for the
 * official lobbies' sign-in ticket.
 *
 * Sign-in: the accounts site (account_service.json's sign_in_page) in an in-app browser sheet
 * (ASWebAuthenticationSession, so the app stays in front), told to come back to a loopback address this file listens on
 * (RFC 8252, as the launcher): http://127.0.0.1:<port>/callback?state=..&refresh_token=... The refresh token becomes a
 * session (Supabase's /auth/v1/token?grant_type=refresh_token), kept in Documents/config/session.dat (the app's own
 * folder, which no other app reads), and the session asks for the lobby ticket (/rest/v1/rpc/lobby_ticket), written to
 * Documents/online_pass.txt - where host.c points SSBU_ONLINE_TICKET_FILE, and which the game reads again at each join.
 * The ticket is renewed at half its life while the app runs (OnlinePass.KeepFresh). At start, a session kept from
 * before is resumed the same way, with no sheet.
 *
 * The publishable key is meant for clients (Account.cs): what it can do is decided by the database's own rules. */
#import <AuthenticationServices/AuthenticationServices.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "account.h"

static NSString *const SERVICE_URL = @"https://gnufjvqwynxmudpgrded.supabase.co";
static NSString *const SERVICE_KEY = @"sb_publishable_v5DkzLiVBpTnDMy6BdpI7A_rqZSSQWz";
static NSString *const SIGN_IN_PAGE = @"https://account.opensmashultimate.com/launcher";

static char status_text[160] = "not signed in";
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static NSString *refresh_token, *access_token;
static NSDate *access_until;
static int renewing;   /* the renewal thread runs */

static void set_status(NSString *s) {
    pthread_mutex_lock(&lock);
    snprintf(status_text, sizeof status_text, "%s", s.UTF8String);
    pthread_mutex_unlock(&lock);
    fprintf(stderr, "[account] %s\n", s.UTF8String);
}

const char *ios_account_status(void) { return status_text; }

static NSString *docs(void) { return [NSString stringWithFormat:@"%s/Documents", getenv("HOME")]; }
static NSString *session_file(void) { return [docs() stringByAppendingPathComponent:@"config/session.dat"]; }
static NSString *ticket_file(void) { return [docs() stringByAppendingPathComponent:@"online_pass.txt"]; }

/* A request to the accounts service, synchronous (the caller is a background thread): the answer's data, nil on failure
 * (*why says why). */
static NSData *request(NSString *method, NSString *path, NSString *body, NSString *bearer, NSString **why) {
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[SERVICE_URL stringByAppendingString:path]]];
    rq.HTTPMethod = method;
    rq.timeoutInterval = 20;
    [rq setValue:SERVICE_KEY forHTTPHeaderField:@"apikey"];
    [rq setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [rq setValue:@"OpenSmash-iOS" forHTTPHeaderField:@"User-Agent"];   /* (#507: some hosts refuse requests without one) */
    if (bearer) [rq setValue:[@"Bearer " stringByAppendingString:bearer] forHTTPHeaderField:@"Authorization"];
    if (body) { [rq setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; rq.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding]; }
    __block NSData *got = nil;
    __block NSString *err = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger code = [(NSHTTPURLResponse *)r statusCode];
        if (e) err = [NSString stringWithFormat:@"cannot reach the accounts server: %@", e.localizedDescription];
        else if (code < 200 || code >= 300) err = [NSString stringWithFormat:@"the accounts server answered %ld", (long)code];
        else got = d;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (why) *why = err;
    return got;
}

static void save_refresh(NSString *t) {
    [NSFileManager.defaultManager createDirectoryAtPath:[session_file() stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    [t writeToFile:session_file() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:session_file() error:nil];
}

/* The session from a refresh token (Account.TokenAsync "refresh_token"): 1, or 0 (*why) */
static int session_from(NSString *rt, NSString **why) {
    NSString *body = [NSString stringWithFormat:@"{\"refresh_token\":\"%@\"}", rt];
    NSData *d = request(@"POST", @"/auth/v1/token?grant_type=refresh_token", body, nil, why);
    if (!d) return 0;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![j isKindOfClass:NSDictionary.class] || ![j[@"access_token"] isKindOfClass:NSString.class]) { if (why) *why = @"the accounts server's answer was not a session"; return 0; }
    access_token = j[@"access_token"];
    refresh_token = j[@"refresh_token"];
    access_until = [NSDate dateWithTimeIntervalSinceNow:[j[@"expires_in"] doubleValue] - 60];
    save_refresh(refresh_token);
    return 1;
}

static long ticket_field(NSString *t, int i) {   /* "<id>|<name>|<expiry>|<issued>.<mac>": field i as a number */
    NSRange dot = [t rangeOfString:@"." options:NSBackwardsSearch];
    NSArray *p = [(dot.location != NSNotFound ? [t substringToIndex:dot.location] : t) componentsSeparatedByString:@"|"];
    return (long)p.count > i ? [p[i] longLongValue] : 0;
}

/* A fresh ticket in Documents/online_pass.txt (OnlinePass.WriteAsync): seconds until it should be renewed, 0 on failure. */
static long write_ticket(void) {
    NSString *why = nil;
    if (!access_token || [access_until timeIntervalSinceNow] <= 0) {
        if (!refresh_token || !session_from(refresh_token, &why)) {
            set_status([NSString stringWithFormat:@"not signed in (%@)", why ?: @"no session"]);
            return 0;
        }
    }
    NSData *d = request(@"POST", @"/rest/v1/rpc/lobby_ticket", @"{}", access_token, &why);
    id t = d ? [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingFragmentsAllowed error:nil] : nil;
    if (![t isKindOfClass:NSString.class]) { set_status([NSString stringWithFormat:@"signed in, no ticket (%@)", why ?: @"bad answer"]); return 0; }
    [(NSString *)t writeToFile:ticket_file() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSArray *p = [t componentsSeparatedByString:@"|"];
    long exp = ticket_field(t, 2), issued = ticket_field(t, 3), now = (long)NSDate.date.timeIntervalSince1970;
    set_status([NSString stringWithFormat:@"signed in as %@", p.count > 1 ? p[1] : @"?"]);
    long life = exp > now ? exp - now : 0;
    if (issued > 0 && exp > issued) life = (exp - issued) / 2 - (now - issued);   /* (renewed at half its life) */
    return life > 60 ? life : 60;
}

static void *renew_thread(void *unused) {
    (void)unused;
    @autoreleasepool {
        for (;;) {
            long wait = write_ticket();
            if (!wait) {   /* (the server out of reach: again in a minute; no session at all: stop) */
                if (!refresh_token) break;
                wait = 60;
            }
            sleep((unsigned)(wait > 3600 ? 3600 : wait));
        }
    }
    pthread_mutex_lock(&lock);
    renewing = 0;
    pthread_mutex_unlock(&lock);
    return NULL;
}

static void start_renewing(void) {
    pthread_mutex_lock(&lock);
    int start = !renewing;
    renewing = 1;
    pthread_mutex_unlock(&lock);
    if (!start) return;
    pthread_t t;
    pthread_create(&t, NULL, renew_thread, NULL);
    pthread_detach(t);
}

void ios_account_start(void) {
    NSString *rt = [NSString stringWithContentsOfFile:session_file() encoding:NSUTF8StringEncoding error:nil];
    rt = [rt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!rt.length) { set_status(@"not signed in: Settings > Online > Account"); return; }
    refresh_token = rt;
    set_status(@"signing in...");
    start_renewing();
}

/* ---- the sign-in sheet and its loopback listener ------------------------------------------------------------------ */
@interface AccountSheet : NSObject <ASWebAuthenticationPresentationContextProviding>
@property(strong) ASWebAuthenticationSession *session;
@end
@implementation AccountSheet
- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:(ASWebAuthenticationSession *)s {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class])
            for (UIWindow *w in ((UIWindowScene *)scene).windows) if (w.isKeyWindow) return w;
    return UIApplication.sharedApplication.windows.firstObject;
}
@end
static AccountSheet *sheet;

static NSString *query_value(NSString *query, NSString *key) {
    for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
        NSRange e = [kv rangeOfString:@"="];
        if (e.location == NSNotFound) continue;
        if ([[kv substringToIndex:e.location] isEqualToString:key])
            return [[[kv substringFromIndex:e.location + 1] stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByRemovingPercentEncoding];
    }
    return nil;
}

static void reply(int c, const char *text) {
    char body[512], head[256];
    int n = snprintf(body, sizeof body, "<!doctype html><meta charset=utf-8><title>OpenSmash</title><body style=\"background:#10131a;"
                     "color:#eef1f6;font:18px system-ui;display:grid;place-items:center;height:90vh\"><p>%s</p>", text);
    int h = snprintf(head, sizeof head, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n"
                     "Connection: close\r\nContent-Length: %d\r\n\r\n", n);
    (void)!write(c, head, (size_t)h);
    (void)!write(c, body, (size_t)n);
}

typedef struct Listen { int fd; char state[64]; } Listen;

/* Waits (at most 10 minutes) for the accounts site's redirect; then the session and the first ticket. */
static void *listen_thread(void *arg) {
    Listen *l = arg;
    @autoreleasepool {
        struct timeval tv = {600, 0};
        setsockopt(l->fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        NSString *rt = nil, *error = nil;
        for (;;) {
            int c = accept(l->fd, NULL, NULL);
            if (c < 0) { error = @"the sign-in took too long: try again"; break; }
            struct timeval ctv = {5, 0};
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &ctv, sizeof ctv);
            char buf[4096];
            ssize_t n = read(c, buf, sizeof buf - 1);
            buf[n > 0 ? n : 0] = 0;
            char *eol = strstr(buf, "\r\n");
            if (eol) *eol = 0;
            NSArray *parts = [@(buf) componentsSeparatedByString:@" "];   /* "GET /callback?state=..&refresh_token=.. HTTP/1.1" */
            NSString *target = parts.count >= 2 && [parts[0] isEqualToString:@"GET"] ? parts[1] : @"";
            NSRange q = [target rangeOfString:@"?"];
            NSString *path = q.location != NSNotFound ? [target substringToIndex:q.location] : target;
            NSString *query = q.location != NSNotFound ? [target substringFromIndex:q.location + 1] : @"";
            BOOL ours = [path isEqualToString:@"/callback"] && [query_value(query, @"state") isEqualToString:@(l->state)];
            NSString *err = ours ? (query_value(query, @"error_description") ?: query_value(query, @"error")) : nil;
            NSString *got = ours ? query_value(query, @"refresh_token") : nil;
            reply(c, got.length ? "Signed in: OpenSmash goes on by itself." : err ? "The sign-in did not work." : "This is OpenSmash's sign-in: nothing to do here.");
            close(c);
            if (err) { error = [@"the sign-in did not work: " stringByAppendingString:err]; break; }
            if (got.length) { rt = got; break; }
        }
        close(l->fd);
        free(l);
        dispatch_async(dispatch_get_main_queue(), ^{ [sheet.session cancel]; sheet = nil; });
        if (rt) {
            NSString *why = nil;
            if (session_from(rt, &why)) start_renewing();
            else set_status([NSString stringWithFormat:@"not signed in (%@)", why]);
        } else set_status([NSString stringWithFormat:@"not signed in (%@)", error]);
    }
    return NULL;
}

void ios_account_sign_in(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sheet) return;   /* (one sheet at a time) */
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = 0, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        socklen_t al = sizeof a;
        if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 4) || getsockname(fd, (struct sockaddr *)&a, &al)) {
            if (fd >= 0) close(fd);
            set_status(@"not signed in (no loopback port)");
            return;
        }
        Listen *l = calloc(1, sizeof *l);
        l->fd = fd;
        uint8_t r[16];
        arc4random_buf(r, sizeof r);
        for (int i = 0; i < 16; i++) snprintf(l->state + 2 * i, 3, "%02x", r[i]);
        NSString *url = [NSString stringWithFormat:@"%@?port=%u&state=%s&provider=discord", SIGN_IN_PAGE, ntohs(a.sin_port), l->state];
        set_status(@"signing in (the sign-in page is open)...");
        pthread_t t;
        pthread_create(&t, NULL, listen_thread, l);
        pthread_detach(t);
        sheet = [AccountSheet new];
        /* (the sheet's own callback scheme is never used: the page comes back to the loopback listener above, which
         * closes the sheet) */
        sheet.session = [[ASWebAuthenticationSession alloc] initWithURL:[NSURL URLWithString:url] callbackURLScheme:@"opensmash"
                                                      completionHandler:^(NSURL *u, NSError *e) { (void)u; (void)e; }];
        sheet.session.presentationContextProvider = sheet;
        sheet.session.prefersEphemeralWebBrowserSession = NO;   /* (Discord's sign-in in Safari is remembered) */
        if (![sheet.session start]) { set_status(@"not signed in (the sign-in page could not open)"); sheet = nil; }
    });
}

void ios_account_sign_out(void) {
    pthread_mutex_lock(&lock);
    refresh_token = access_token = nil;
    pthread_mutex_unlock(&lock);
    [NSFileManager.defaultManager removeItemAtPath:session_file() error:nil];
    [NSFileManager.defaultManager removeItemAtPath:ticket_file() error:nil];
    set_status(@"not signed in");
}
