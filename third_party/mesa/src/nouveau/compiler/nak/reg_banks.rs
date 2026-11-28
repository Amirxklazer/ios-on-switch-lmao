// Copyright © 2026 Bruno St John
// SPDX-License-Identifier: MIT

//! Register banks for SM50 register allocation. On GM20B an instruction
//! reading two source registers of one bank (register % 4) issues a cycle
//! later for each extra read from that bank, so RA chooses the free register
//! with the lowest loop-weighted conflict cost across all co-read partners.

use crate::ir::*;

use rustc_hash::FxHashMap;

pub const NUM_BANKS: u32 = 4;

pub fn bank(reg: u32) -> u32 {
    reg % NUM_BANKS
}

pub fn loop_depth_weight(loop_depth: usize) -> u64 {
    1_u64 << loop_depth.min(8)
}

fn reads_register_banks(op: &Op, sm: u8) -> bool {
    !op.is_virtual() && (op.has_fixed_latency(sm) || matches!(op, Op::Xmad(_)))
}

/// For each GPR SSA component of a block, the instructions that read it
/// beside other GPR SSA components, and those co-read partners.
pub struct BankPartners {
    uses: FxHashMap<SSAValue, Vec<(usize, Vec<SSAValue>)>>,
    weight: u64,
}

impl BankPartners {
    pub fn for_block(
        b: &BasicBlock,
        sm: u8,
        loop_depth: usize,
    ) -> Option<BankPartners> {
        if sm >= 70 {
            return None;
        }
        let mut uses: FxHashMap<SSAValue, Vec<(usize, Vec<SSAValue>)>> =
            Default::default();
        for (ip, instr) in b.instrs.iter().enumerate() {
            if !reads_register_banks(&instr.op, sm) {
                continue;
            }
            let mut read: Vec<SSAValue> = Vec::new();
            for src in instr.srcs() {
                if let SrcRef::SSA(ssa) = &src.src_ref {
                    for &comp in ssa.iter() {
                        if comp.file() == RegFile::GPR && !read.contains(&comp)
                        {
                            read.push(comp);
                        }
                    }
                }
            }
            if read.len() < 2 {
                continue;
            }
            for &ssa in &read {
                let others = read.iter().copied().filter(|&o| o != ssa);
                uses.entry(ssa).or_default().push((ip, others.collect()));
            }
        }
        Some(BankPartners {
            uses,
            weight: loop_depth_weight(loop_depth),
        })
    }

    /// Loop-weighted conflict cost per register bank for `ssa` across all of
    /// its uses after `ip`.
    pub fn bank_costs(
        &self,
        ssa: SSAValue,
        ip: usize,
        reg_of: impl Fn(SSAValue) -> Option<u32>,
    ) -> [u64; NUM_BANKS as usize] {
        let mut costs = [0_u64; NUM_BANKS as usize];
        let Some(uses) = self.uses.get(&ssa) else {
            return costs;
        };
        let first = uses.partition_point(|(uip, _)| *uip <= ip);
        for (_, partners) in &uses[first..] {
            for &p in partners {
                if let Some(reg) = reg_of(p) {
                    costs[bank(reg) as usize] =
                        costs[bank(reg) as usize].saturating_add(self.weight);
                }
            }
        }
        costs
    }
}

/// Loop-weighted count of parallel-copy register moves left by RA.
pub fn weighted_parcopy_moves(s: &Shader<'_>) -> u64 {
    let mut moves = 0_u64;
    for f in &s.functions {
        for (b_idx, b) in f.blocks.iter().enumerate() {
            let weight = loop_depth_weight(f.blocks.loop_depth(b_idx));
            for i in &b.instrs {
                if let Op::ParCopy(pc) = &i.op {
                    let count = pc
                        .dsts_srcs
                        .iter()
                        .filter(|(d, src)| d.as_reg() != src.src_ref.as_reg())
                        .count() as u64;
                    moves = moves.saturating_add(count.saturating_mul(weight));
                }
            }
        }
    }
    moves
}

/// Loop-weighted extra register-file reads a program's ALU instructions pay
/// for reading one bank multiple times.
pub fn weighted_extra_reads(s: &Shader<'_>) -> u64 {
    let mut extra = 0_u64;
    for f in &s.functions {
        for (b_idx, b) in f.blocks.iter().enumerate() {
            let weight = loop_depth_weight(f.blocks.loop_depth(b_idx));
            for i in &b.instrs {
                if !reads_register_banks(&i.op, s.sm.sm()) {
                    continue;
                }
                let mut regs: Vec<u32> = Vec::new();
                for src in i.srcs() {
                    if let SrcRef::Reg(r) = &src.src_ref {
                        if r.file() == RegFile::GPR {
                            for c in 0..u32::from(r.comps()) {
                                let idx = r.base_idx() + c;
                                if !regs.contains(&idx) {
                                    regs.push(idx);
                                }
                            }
                        }
                    }
                }
                let mut per_bank = [0_u64; NUM_BANKS as usize];
                for r in regs {
                    per_bank[bank(r) as usize] += 1;
                }
                let block_extra: u64 =
                    per_bank.iter().map(|n| n.saturating_sub(1)).sum();
                extra = extra.saturating_add(block_extra.saturating_mul(weight));
            }
        }
    }
    extra
}

pub fn should_keep_bank_alloc(
    bank_conflicts: u64,
    first_fit_conflicts: u64,
    bank_moves: u64,
    first_fit_moves: u64,
) -> bool {
    let extra_moves = bank_moves.saturating_sub(first_fit_moves);
    if extra_moves == 0 {
        return bank_conflicts <= first_fit_conflicts;
    }
    let conflicts_saved = first_fit_conflicts.saturating_sub(bank_conflicts);
    conflicts_saved > 4 * extra_moves
}

#[cfg(test)]
mod reg_bank_tests {
    use super::*;
    use crate::ssa_value::SSAValueAllocator;

    fn ffma_instr(a: SSAValue, b: SSAValue, c: SSAValue, d: SSAValue) -> Instr {
        Instr::new(OpFFma {
            dst: d.into(),
            srcs: [a.into(), b.into(), c.into()],
            saturate: false,
            rnd_mode: FRndMode::NearestEven,
            ftz: false,
            dnz: false,
        })
    }

    #[test]
    fn bank_costs_count_all_uses_multi_component_and_loop_depth() {
        let mut alloc = SSAValueAllocator::new();
        let a = alloc.alloc(RegFile::GPR);
        let b = alloc.alloc(RegFile::GPR);
        let c = alloc.alloc(RegFile::GPR);
        let d = alloc.alloc(RegFile::GPR);
        let vec_src = alloc.alloc_vec(RegFile::GPR, 2);
        let mut labels = LabelAllocator::new();

        // Five uses of `a` with `b` (exceeds old USES_CONSIDERED=3 cap) plus a
        // multi-component operand co-read with `a`.
        let mut instrs = Vec::new();
        for _ in 0..5 {
            instrs.push(ffma_instr(a, b, c, d));
        }
        instrs.push(Instr::new(OpFAdd {
            dst: d.into(),
            srcs: [a.into(), vec_src.clone().into()],
            saturate: false,
            rnd_mode: FRndMode::NearestEven,
            ftz: false,
        }));

        let block = BasicBlock {
            label: labels.alloc(),
            uniform: true,
            instrs,
        };
        let partners = BankPartners::for_block(&block, 53, 2).unwrap();
        let costs = partners.bank_costs(a, 0, |ssa| {
            if ssa == b {
                Some(4) // bank 0
            } else if ssa == c {
                Some(5) // bank 1
            } else if ssa == vec_src[0] {
                Some(6) // bank 2
            } else if ssa == vec_src[1] {
                Some(7) // bank 3
            } else {
                None
            }
        });
        // ip = 0 excludes instr 0, so 4 FFMA uses * weight(4) = 16 for b and c,
        // and 1 multi-component use * weight(4) = 4 for vec_src[0] and vec_src[1].
        assert_eq!(costs, [16, 16, 4, 4]);
    }

    #[test]
    fn heuristic_keeps_bank_alloc_when_weighted_savings_exceed_4x_extra_moves() {
        assert!(should_keep_bank_alloc(0, 5, 1, 0));
        assert!(!should_keep_bank_alloc(0, 4, 1, 0));
        assert!(should_keep_bank_alloc(2, 2, 0, 0));
        assert!(should_keep_bank_alloc(1, 10, 2, 0));
        assert!(!should_keep_bank_alloc(3, 10, 2, 0));
    }
}
