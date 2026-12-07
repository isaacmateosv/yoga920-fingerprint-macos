// yogafp-odcheck — Verify a local macOS user's OpenDirectory password from stdin (user\0password).
// Never takes passwords on argv. Exit 0 = valid, 1 = invalid, 2 = usage/error.
#import <Foundation/Foundation.h>
#import <OpenDirectory/OpenDirectory.h>
#include <string.h>
#include <unistd.h>

int main(void) {
    @autoreleasepool {
        char buf[4096];
        size_t len = 0;
        while (len < sizeof(buf)) {
            ssize_t n = read(STDIN_FILENO, buf + len, sizeof(buf) - len);
            if (n < 0) {
                memset_s(buf, sizeof(buf), 0, sizeof(buf));
                return 2;
            }
            if (n == 0) break;
            len += (size_t)n;
        }
        if (len == 0 || len >= sizeof(buf)) {
            memset_s(buf, sizeof(buf), 0, sizeof(buf));
            return 2;
        }
        char *sep = memchr(buf, '\0', len);
        if (!sep || sep == buf || (size_t)(sep + 1 - buf) >= len) {
            memset_s(buf, sizeof(buf), 0, sizeof(buf));
            return 2;
        }
        NSString *user = [[NSString alloc] initWithBytes:buf length:(NSUInteger)(sep - buf) encoding:NSUTF8StringEncoding];
        NSString *pass = [[NSString alloc] initWithBytes:sep + 1 length:(NSUInteger)(buf + len - (sep + 1)) encoding:NSUTF8StringEncoding];
        memset_s(buf, sizeof(buf), 0, sizeof(buf));

        if (!user.length || !pass.length) {
            return 2;
        }
        NSError *err = nil;
        ODNode *node = [ODNode nodeWithSession:[ODSession defaultSession] type:kODNodeTypeAuthentication error:&err];
        if (!node) return 2;
        ODRecord *rec = [node recordWithRecordType:kODRecordTypeUsers name:user attributes:nil error:&err];
        if (!rec) return 1;
        BOOL ok = [rec verifyPassword:pass error:&err];
        return ok ? 0 : 1;
    }
}
