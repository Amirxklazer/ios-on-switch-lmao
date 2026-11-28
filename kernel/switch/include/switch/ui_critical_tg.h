// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef SWITCH_UI_CRITICAL_TG_H
#define SWITCH_UI_CRITICAL_TG_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline bool switch_ui_critical_streq(const char *a, const char *b)
{
    if (a == NULL || b == NULL) {
        return false;
    }
    while (*a != '\0' && *a == *b) {
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

static inline bool switch_ui_critical_tg_name(const char *name)
{
    return switch_ui_critical_streq(name, "backboardd") || switch_ui_critical_streq(name, "com.apple.backboardd") ||
           switch_ui_critical_streq(name, "SpringBoard") || switch_ui_critical_streq(name, "com.apple.SpringBoard");
}

static inline bool switch_ui_critical_exec_path(const char *path)
{
    if (path == NULL) {
        return false;
    }
    const char *base = path;
    for (const char *p = path; *p != '\0'; p++) {
        if (*p == '/') {
            base = p + 1;
        }
    }
    return switch_ui_critical_streq(base, "backboardd") || switch_ui_critical_streq(base, "SpringBoard");
}

static inline bool switch_ui_critical_wi_type(uint32_t create_flags, uint32_t type_mask, uint32_t ca_render_server,
                                              uint32_t frame_compositor)
{
    const uint32_t wi_type = create_flags & type_mask;
    return wi_type == ca_render_server || wi_type == frame_compositor;
}

/*
 * Promote a thread group to UI-critical without violating thread_group_valid_flags():
 * CRITICAL is mutually exclusive with APPLICATION/EFFICIENT/BEST_EFFORT, while
 * STRICT_TIMERS is shared and alone suffices for timer_call.c to disable coalescing slop.
 */
static inline uint32_t switch_ui_critical_promote_flags(uint32_t current_flags, uint32_t exclusive_mask,
                                                        uint32_t default_flag, uint32_t critical_flag,
                                                        uint32_t strict_timers_flag)
{
    uint32_t add = strict_timers_flag;
    if ((current_flags & exclusive_mask) == default_flag) {
        add |= critical_flag;
    }
    return add;
}

#ifdef __cplusplus
}
#endif

#endif /* SWITCH_UI_CRITICAL_TG_H */
