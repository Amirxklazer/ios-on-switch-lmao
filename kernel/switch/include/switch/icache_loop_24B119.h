// SPDX-License-Identifier: GPL-2.0-only
/*
 * libsystem_platform's _sys_icache_invalidate loop pattern for 24B119.
 * Retained in its own per-build table so 24B119 can diverge from 21H461 without
 * cross-version coupling; sleh.c memcmp-verifies every instruction word at runtime
 * and falls back to single-line IC IVAU trapping if the bytes do not match.
 */
#ifndef SWITCH_ICACHE_LOOP_24B119_H
#define SWITCH_ICACHE_LOOP_24B119_H

#include <stdint.h>

#define SWITCH_ICACHE_LOOP_BUILD     "24B119"
#define SWITCH_ICACHE_LOOP_LINE_REG  9
#define SWITCH_ICACHE_LOOP_COUNT_REG 10
#define SWITCH_ICACHE_LOOP_EXIT      (9 * sizeof(uint32_t))
#define SWITCH_ICACHE_LOOP_LINE      64
#define SWITCH_ICACHE_LOOP_CHUNK     4096

static const uint32_t switch_sys_icache_invalidate_loop[] = {
    0xd50b7529, /* ic   ivau, x9 */
    0x91010129, /* add  x9, x9, #0x40 */
    0xf1000442, /* subs x2, x2, #1 */
    0x54000081, /* b.ne +0x10 */
    0xb4000103, /* cbz  x3, +0x20 */
    0xd5033b9f, /* dsb  ish */
    0xd2800282, /* mov  x2, #0x14 */
    0xb100054a, /* adds x10, x10, #1 */
    0x54ffff01, /* b.ne -0x20 (the ic ivau) */
    0xd5033b9f, /* dsb  ish: loop exit */
};

#endif
