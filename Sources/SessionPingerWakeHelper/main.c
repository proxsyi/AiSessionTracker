#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/pwr_mgt/IOPMKeys.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifdef TRACKER_CLI_WAKE
#ifdef TRACKER_PREVIEW_WAKE
#ifdef TRACKER_PRODUCTION_WAKE
#define HELPER_VERSION "tracker-cli-wake-1"
#define PREVIEW_OWNER_IDENTIFIER "com.proxsyi.sessiontracker.shared-cli-ping"
#define ALLOWED_UID_PATH "/Library/Application Support/SessionTrackerProductionWake/allowed_uid"
#else
#define HELPER_VERSION "preview-wake-1"
#define PREVIEW_OWNER_IDENTIFIER "com.proxsyi.sessiontracker.rustpreview.shared-ping"
#define ALLOWED_UID_PATH "/Library/Application Support/SessionTrackerRustPreviewWake/allowed_uid"
#endif
#else
#define HELPER_VERSION "cli-wake-2"
#define CLAUDE_OWNER_IDENTIFIER "com.proxsyi.sessiontracker.cli.claude"
#define CODEX_OWNER_IDENTIFIER "com.proxsyi.sessiontracker.cli.codex"
#define ALLOWED_UID_PATH "/Library/Application Support/SessionTrackerCLI/allowed_uid"
#endif
#else
#define HELPER_VERSION "4"
#define LEGACY_OWNER_IDENTIFIER "com.proxsyi.sessiontracker"
#define CLAUDE_OWNER_IDENTIFIER "com.proxsyi.sessiontracker.claude"
#define CODEX_OWNER_IDENTIFIER "com.proxsyi.sessiontracker.codex"
#define ALLOWED_UID_PATH "/Library/Application Support/SessionTracker/allowed_uid"
#endif

static void print_usage(void) {
#ifdef TRACKER_PREVIEW_WAKE
    fprintf(stderr, "usage: preview-wake-helper version | status | schedule shared <unix-seconds> | cancel shared <unix-seconds> | purge shared\n");
#elif defined(TRACKER_CLI_WAKE)
    fprintf(stderr, "usage: cli-wake-helper version | status | schedule <claude|codex> <unix-seconds> | cancel <claude|codex> <unix-seconds> | purge <claude|codex>\n");
#else
    fprintf(stderr, "usage: wake-helper version | schedule <claude|codex> <unix-seconds> | cancel <claude|codex> <unix-seconds> | purge <claude|codex|legacy> | hold <seconds> | sleep\n");
#endif
}

static CFStringRef owner_for_channel(const char *channel) {
#ifdef TRACKER_PREVIEW_WAKE
    if (strcmp(channel, "shared") == 0) return CFSTR(PREVIEW_OWNER_IDENTIFIER);
#else
    if (strcmp(channel, "claude") == 0) return CFSTR(CLAUDE_OWNER_IDENTIFIER);
    if (strcmp(channel, "codex") == 0) return CFSTR(CODEX_OWNER_IDENTIFIER);
#endif
    return NULL;
}

static CFStringRef owner_for_purge_target(const char *target) {
#ifndef TRACKER_CLI_WAKE
    if (strcmp(target, "legacy") == 0) return CFSTR(LEGACY_OWNER_IDENTIFIER);
#endif
    return owner_for_channel(target);
}

static int caller_is_allowed(void) {
    FILE *file = fopen(ALLOWED_UID_PATH, "r");
    if (file == NULL) return 0;
    struct stat info;
    if (fstat(fileno(file), &info) != 0 || info.st_uid != 0 || !S_ISREG(info.st_mode) || (info.st_mode & 0022) != 0) {
        fclose(file);
        return 0;
    }
    unsigned long allowed_uid = 0;
    int parsed = fscanf(file, "%lu", &allowed_uid);
    fclose(file);
    return parsed == 1 && allowed_uid == (unsigned long)getuid();
}

static int parse_timestamp(const char *value, double *timestamp) {
    char *end = NULL;
    errno = 0;
    double parsed = strtod(value, &end);
    if (errno != 0 || end == value || *end != '\0' || !isfinite(parsed)) return 0;
    double now = (double)time(NULL);
    if (parsed < now - 600.0 || parsed > now + (9.0 * 24.0 * 60.0 * 60.0)) return 0;
    *timestamp = parsed;
    return 1;
}

static CFDateRef create_date(double unix_timestamp) {
    return CFDateCreate(kCFAllocatorDefault, unix_timestamp - kCFAbsoluteTimeIntervalSince1970);
}

static int report_result(const char *operation, IOReturn result) {
    if (result == kIOReturnSuccess) return 0;
    fprintf(stderr, "%s failed (IOReturn 0x%08x)\n", operation, result);
    return 1;
}

static int purge_events_for_owner(CFStringRef owner) {
    CFArrayRef events = IOPMCopyScheduledPowerEvents();
    if (events == NULL) return 0;

    int failed = 0;
    CFIndex count = CFArrayGetCount(events);
    for (CFIndex index = 0; index < count; index++) {
        CFTypeRef value = CFArrayGetValueAtIndex(events, index);
        if (value == NULL || CFGetTypeID(value) != CFDictionaryGetTypeID()) continue;

        CFDictionaryRef event = (CFDictionaryRef)value;
        CFStringRef scheduled_by = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventAppNameKey));
        CFStringRef event_type = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventTypeKey));
        CFDateRef event_time = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventTimeKey));
        if (scheduled_by == NULL || event_type == NULL || event_time == NULL) continue;
        if (CFGetTypeID(scheduled_by) != CFStringGetTypeID()
            || CFGetTypeID(event_type) != CFStringGetTypeID()
            || CFGetTypeID(event_time) != CFDateGetTypeID()) continue;
        if (!CFEqual(scheduled_by, owner) || !CFEqual(event_type, CFSTR(kIOPMAutoWake))) continue;

        IOReturn result = IOPMCancelScheduledPowerEvent(event_time, owner, event_type);
        if (result != kIOReturnSuccess) {
            report_result("purge", result);
            failed = 1;
        }
    }
    CFRelease(events);
    return failed;
}

int main(int argc, const char *argv[]) {
    if (argc == 2 && strcmp(argv[1], "version") == 0) {
        puts(HELPER_VERSION);
        return 0;
    }

    if (geteuid() != 0) {
        fprintf(stderr, "wake helper must be installed root-owned with mode 4755\n");
        return 77;
    }
    if (!caller_is_allowed()) {
        fprintf(stderr, "wake helper rejected this user\n");
        return 77;
    }

#ifdef TRACKER_CLI_WAKE
    // Read-only probe: reaching this point verifies effective privilege and
    // that root's registration permits the current real uid.
    if (argc == 2 && strcmp(argv[1], "status") == 0) {
        puts("ready");
        return 0;
    }
#endif

#ifndef TRACKER_CLI_WAKE
    if (argc == 2 && strcmp(argv[1], "sleep") == 0) {
        io_connect_t power_connection = IOPMFindPowerManagement(MACH_PORT_NULL);
        if (power_connection == IO_OBJECT_NULL) {
            fprintf(stderr, "could not connect to macOS power management\n");
            return 1;
        }
        IOReturn result = IOPMSleepSystem(power_connection);
        IOServiceClose(power_connection);
        return report_result("sleep", result);
    }

    if (argc == 3 && strcmp(argv[1], "hold") == 0) {
        char *end = NULL;
        long seconds = strtol(argv[2], &end, 10);
        if (end == argv[2] || *end != '\0' || seconds < 5 || seconds > 120) {
            fprintf(stderr, "invalid wake hold duration\n");
            return 64;
        }
        IOPMAssertionID assertion_id = kIOPMNullAssertionID;
        IOReturn result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventSystemSleep,
            kIOPMAssertionLevelOn,
            CFSTR("Session Pinger scheduled wake"),
            &assertion_id
        );
        if (result != kIOReturnSuccess) {
            return report_result("hold", result);
        }
        sleep((unsigned int)seconds);
        IOPMAssertionRelease(assertion_id);
        return 0;
    }

#endif
    if (argc == 3 && strcmp(argv[1], "purge") == 0) {
        CFStringRef owner = owner_for_purge_target(argv[2]);
        if (owner == NULL) {
            fprintf(stderr, "invalid wake purge target\n");
            return 64;
        }
        return purge_events_for_owner(owner);
    }

    if (argc == 4 && (strcmp(argv[1], "schedule") == 0 || strcmp(argv[1], "cancel") == 0)) {
        CFStringRef owner = owner_for_channel(argv[2]);
        if (owner == NULL) {
            fprintf(stderr, "invalid wake channel\n");
            return 64;
        }
        double timestamp = 0;
        if (!parse_timestamp(argv[3], &timestamp)) {
            fprintf(stderr, "invalid or unsafe wake timestamp\n");
            return 64;
        }
        CFDateRef date = create_date(timestamp);
        if (date == NULL) {
            fprintf(stderr, "could not create wake date\n");
            return 1;
        }
        CFStringRef event_type = CFSTR(kIOPMAutoWake);
        IOReturn result = strcmp(argv[1], "schedule") == 0
            ? IOPMSchedulePowerEvent(date, owner, event_type)
            : IOPMCancelScheduledPowerEvent(date, owner, event_type);
        CFRelease(date);
        return report_result(argv[1], result);
    }

    print_usage();
    return 64;
}
