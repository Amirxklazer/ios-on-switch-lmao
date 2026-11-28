/* SPDX-License-Identifier: MIT */
#pragma once
#ifndef __cplusplus
#include <stdbool.h>
#endif
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
struct switch_gpu_clock_state {
	uint32_t maximum_khz, minimum_khz, ceiling_khz, requested_khz;
};

/* Thread context. A zero request restores the boot ceiling. Only divider-reachable qualified rates are selected;
 * applied is the actual ceiling, which may be below the request. No voltage or PLL VCO change is authorized. */
int switch_gpu_clock_get(struct switch_gpu_clock_state *state);
int switch_gpu_clock_ceiling(uint32_t requested_khz, uint32_t *applied_khz);
void switch_gpu_power_policy(uint32_t max_khz, int boost_allowed, int gpu_temp_c);
void switch_gpu_cltm_ceiling_pct(unsigned int percent);

#if (defined(DEVELOPMENT) && DEVELOPMENT) || (defined(DEBUG) && DEBUG)
struct switch_gpu_dvfs_snapshot {
	uint32_t active_khz;
	int32_t cur_uv;
	uint32_t cap_khz;
	uint32_t opps;
	uint32_t busy_pm;
	int32_t gpu_temp_c;
	bool on;
	bool low;
	bool railed;
	bool boost_allowed;
};

int switch_gpu_dvfs_snapshot(struct switch_gpu_dvfs_snapshot *out);
#endif
#ifdef __cplusplus
}
#endif
