// Copyright © 2024 Valve Corporation
// SPDX-License-Identifier: MIT

use crate::ir::*;
use crate::opt_instr_sched_common::*;
use crate::reg_tracker::RegRefIterable;
use crate::reg_tracker::RegTracker;
use std::cmp::max;
use std::cmp::Reverse;
use std::collections::BinaryHeap;

struct RegUse<T: Clone> {
    reads: Vec<T>,
    write: Option<T>,
}

impl<T: Clone> RegUse<T> {
    pub fn new() -> Self {
        RegUse {
            reads: Vec::new(),
            write: None,
        }
    }

    pub fn add_read(&mut self, dep: T) {
        self.reads.push(dep);
    }

    pub fn set_write(&mut self, dep: T) {
        self.write = Some(dep);
        self.reads.clear();
    }
}

fn generate_dep_graph(sm: &ShaderModelInfo, instrs: &[Instr]) -> DepGraph {
    let mut g = DepGraph::new((0..instrs.len()).map(|_| Default::default()));

    // Maps registers to RegUse<ip, src_dst_idx>.  Predicates are
    // represented by src_idx = usize::MAX.
    let mut uses: Box<RegTracker<RegUse<(usize, usize)>>> =
        Box::new(RegTracker::new_with(&|| RegUse::new()));

    let mut last_memory_op = None;
    let mut last_barrier_op = None;

    for ip in (0..instrs.len()).rev() {
        let instr = &instrs[ip];

        if let Some(bar_ip) = last_barrier_op {
            g.add_edge(ip, bar_ip, EdgeLabel { latency: 0 });
        }

        match side_effect_type(&instr.op) {
            SideEffect::None => (),
            SideEffect::Barrier => {
                let last_ip = last_barrier_op.unwrap_or(instrs.len());
                for other_ip in (ip + 1)..last_ip {
                    g.add_edge(ip, other_ip, EdgeLabel { latency: 0 });
                }
                last_barrier_op = Some(ip);
            }
            SideEffect::Memory => {
                if let Some(mem_ip) = last_memory_op {
                    g.add_edge(ip, mem_ip, EdgeLabel { latency: 0 });
                }
                last_memory_op = Some(ip);
            }
        }

        uses.for_each_instr_dst_mut(instr, |i, u| {
            if let Some((w_ip, w_dst_idx)) = u.write {
                let mut latency = sm.waw_latency(
                    &instr.op,
                    i,
                    !instr.pred.pred_ref.is_none(),
                    &instrs[w_ip].op,
                    w_dst_idx,
                );
                if sm.op_needs_scoreboard(&instr.op) {
                    // Barriers take two cycles to become active
                    latency = max(latency, 2);
                }
                g.add_edge(ip, w_ip, EdgeLabel { latency });
            }

            for &(r_ip, r_src_idx) in &u.reads {
                let mut latency = if r_src_idx == usize::MAX {
                    sm.paw_latency(&instr.op, i)
                } else {
                    sm.raw_latency(&instr.op, i, &instrs[r_ip].op, r_src_idx)
                };

                latency =
                    max(latency, estimate_variable_latency(sm, &instr.op));

                g.add_edge(ip, r_ip, EdgeLabel { latency });
            }
        });
        uses.for_each_instr_src_mut(instr, |i, u| {
            if let Some((w_ip, w_dst_idx)) = u.write {
                let mut latency =
                    sm.war_latency(&instr.op, i, &instrs[w_ip].op, w_dst_idx);
                if sm.op_needs_scoreboard(&instr.op) {
                    // Barriers take two cycles to become active
                    latency = max(latency, 2);
                }
                g.add_edge(ip, w_ip, EdgeLabel { latency });
            }
        });

        // We're iterating in reverse, so writes are logically first
        uses.for_each_instr_dst_mut(instr, |i, c| {
            c.set_write((ip, i));
        });
        uses.for_each_instr_pred_mut(instr, |c| {
            c.add_read((ip, usize::MAX));
        });
        uses.for_each_instr_src_mut(instr, |i, c| {
            c.add_read((ip, i));
        });

        // Initialize this node's distance to the end
        let mut ready_cycle = (0..instr.dsts().len())
            .map(|i| sm.worst_latency(&instr.op, i))
            .max()
            .unwrap_or(0);

        let var_latency = estimate_variable_latency(sm, &instr.op)
            + sm.exec_latency(&instrs[instrs.len() - 1].op);
        ready_cycle = max(ready_cycle, var_latency);

        let label = &mut g.nodes[ip].label;
        label.exec_latency = sm.exec_latency(&instr.op);
        label.ready_cycle = ready_cycle;
    }

    g
}

fn new_future_ready_instr<E>(
    g: &graph::Graph<NodeLabel, E>,
    i: usize,
) -> FutureReadyInstr {
    let label = &g.nodes[i].label;
    // NodeLabel::ready_cycle is the earliest beginning cycle for the
    // instruction, but we need the earliest end cycle for the instruction.
    let ready_cycle = label.ready_cycle.saturating_sub(label.exec_latency);
    FutureReadyInstr {
        ready_cycle: Reverse(ready_cycle),
        index: i,
    }
}

fn generate_order(
    g: &mut DepGraph,
    init_ready_list: Vec<usize>,
) -> (Vec<usize>, u64) {
    let mut ready_instrs: BinaryHeap<ReadyInstr> = BinaryHeap::new();
    let mut future_ready_instrs: BinaryHeap<FutureReadyInstr> = init_ready_list
        .into_iter()
        .map(|i| new_future_ready_instr(g, i))
        .collect();

    let mut current_cycle = 0u32;
    let mut instr_order = Vec::with_capacity(g.nodes.len());
    loop {
        // Move ready instructions to the ready list
        loop {
            let Some(fri) = future_ready_instrs.peek() else {
                break;
            };
            if current_cycle < fri.ready_cycle.0 {
                break;
            }
            ready_instrs.push(ReadyInstr::new(g, fri.index));
            future_ready_instrs.pop();
        }

        // Pick a ready instruction
        let next_idx = match ready_instrs.pop() {
            None => match future_ready_instrs.peek() {
                None => break, // Both lists are empty. We're done!
                Some(&FutureReadyInstr {
                    ready_cycle: Reverse(ready_cycle),
                    ..
                }) => {
                    // Fast-forward time to when the next instr is ready
                    assert!(ready_cycle > current_cycle);
                    current_cycle = ready_cycle;
                    continue;
                }
            },
            Some(ReadyInstr { index, .. }) => index,
        };

        // Schedule the instuction
        instr_order.push(next_idx);
        current_cycle += g.nodes[next_idx].label.exec_latency;

        let outgoing_edges =
            std::mem::take(&mut g.nodes[next_idx].outgoing_edges);
        for edge in outgoing_edges.into_iter() {
            let dep_instr = &mut g.nodes[edge.head_idx].label;
            dep_instr.ready_cycle =
                max(dep_instr.ready_cycle, current_cycle + edge.label.latency);
            dep_instr.num_uses -= 1;
            if dep_instr.num_uses == 0 {
                future_ready_instrs
                    .push(new_future_ready_instr(g, edge.head_idx));
            }
        }
    }

    (instr_order, u64::from(current_cycle))
}

fn boost_branch_induction_priority(g: &mut DepGraph, instrs: &[Instr]) {
    const INDUCTION_PRIORITY_BOOST: u32 = 32;
    let mut pred_producers = vec![false; instrs.len()];
    let mut induction_producers = vec![false; instrs.len()];

    for (ip, instr) in instrs.iter().enumerate() {
        let is_branch_pred = matches!(
            instr.op,
            Op::ISetP(_)
                | Op::FSetP(_)
                | Op::HSetP2(_)
                | Op::PSetP(_)
                | Op::PLop3(_)
        ) && g.nodes[ip].outgoing_edges.iter().any(|e| {
            matches!(
                instrs[e.head_idx].op,
                Op::Bra(_) | Op::Brk(_) | Op::Cont(_) | Op::Exit(_)
            ) && e.label.latency > 0
        });
        if is_branch_pred {
            pred_producers[ip] = true;
        }
    }

    for (ip, instr) in instrs.iter().enumerate() {
        if matches!(
            instr.op,
            Op::IAdd2(_) | Op::IAdd3(_) | Op::Lea(_)
        ) && g.nodes[ip]
            .outgoing_edges
            .iter()
            .any(|e| pred_producers[e.head_idx] && e.label.latency > 0)
        {
            induction_producers[ip] = true;
        }
    }

    for ip in 0..instrs.len() {
        if pred_producers[ip] || induction_producers[ip] {
            g.nodes[ip].label.cycles_to_end = g.nodes[ip]
                .label
                .cycles_to_end
                .saturating_add(INDUCTION_PRIORITY_BOOST);
        }
    }
}

fn sched_buffer(
    sm: &ShaderModelInfo,
    instrs: Vec<Instr>,
) -> (impl Iterator<Item = Instr> + use<>, u64) {
    let mut g = generate_dep_graph(sm, &instrs);
    let init_ready_list = calc_statistics(&mut g);
    boost_branch_induction_priority(&mut g, &instrs);
    // save_graphviz(&instrs, &g).unwrap();
    g.reverse();
    let (new_order, cycle_count) = generate_order(&mut g, init_ready_list);

    // Apply the new instruction order
    let mut instrs: Vec<Option<Instr>> = instrs.into_iter().map(Some).collect();
    let instrs = new_order.into_iter().rev().map(move |i| {
        std::mem::take(&mut instrs[i]).expect("Instruction scheduled twice")
    });
    (instrs, cycle_count)
}

impl Function {
    pub fn opt_instr_sched_postpass(&mut self, sm: &ShaderModelInfo) -> u64 {
        let mut num_static_cycles = 0u64;
        for i in 0..self.blocks.len() {
            let block = &mut self.blocks[i];

            let orig_instr_count = block.instrs.len();
            let instrs = std::mem::take(&mut block.instrs);
            let (instrs, cycle_count) = sched_buffer(sm, instrs);
            block.instrs = instrs.collect();
            assert_eq!(orig_instr_count, block.instrs.len());

            let block_weight = estimate_block_weight(&self.blocks, i);
            num_static_cycles = cycle_count
                .checked_mul(block_weight)
                .expect("Cycle count estimate overflow")
                .checked_add(num_static_cycles)
                .expect("Cycle count estimate overflow");
        }
        num_static_cycles
    }
}

impl Shader<'_> {
    /// Post-RA instruction scheduling
    ///
    /// Uses the popular latency-weighted-depth heuristic.
    /// See eg. Cooper & Torczon's "Engineering A Compiler", 3rd ed.
    /// Chapter 12.3 "Local scheduling"
    pub fn opt_instr_sched_postpass(&mut self) {
        self.info.num_static_cycles = 0;
        for f in &mut self.functions {
            self.info.num_static_cycles += f.opt_instr_sched_postpass(self.sm);
        }
    }
}

#[cfg(all(test, nak_host_tests))]
mod postpass_sched_tests {
    use super::*;

    fn gpr(r: u32) -> RegRef {
        RegRef::new(RegFile::GPR, r, 1)
    }

    fn pred(p: u32) -> RegRef {
        RegRef::new(RegFile::Pred, p, 1)
    }

    fn ffma(dst: u32, a: u32, b: u32, c: u32) -> Instr {
        Instr::new(OpFFma {
            dst: Dst::Reg(gpr(dst)),
            srcs: [
                Src::from(gpr(a)),
                Src::from(gpr(b)),
                Src::from(gpr(c)),
            ],
            dnz: false,
            ftz: false,
            rnd_mode: FRndMode::NearestEven,
            saturate: false,
        })
    }

    #[test]
    fn loop_induction_and_isetp_hoist_ahead_of_independent_ffmas() {
        let sm = ShaderModelInfo::new(53, 64);
        let mut labels = LabelAllocator::new();
        let target = labels.alloc();

        let mut bra = Instr::new(OpBra {
            target,
            cond: SrcRef::True.into(),
        });
        bra.pred = Pred {
            pred_ref: PredRef::Reg(pred(0)),
            pred_inv: false,
        };

        let instrs = vec![
            ffma(10, 10, 20, 21),
            ffma(11, 11, 20, 21),
            ffma(12, 12, 20, 21),
            ffma(13, 13, 20, 21),
            ffma(14, 14, 20, 21),
            ffma(15, 15, 20, 21),
            Instr::new(OpIAdd2 {
                dst: Dst::Reg(gpr(2)),
                carry_out: Dst::None,
                srcs: [Src::from(gpr(2)), Src::from(1u32)],
            }),
            Instr::new(OpISetP {
                dst: Dst::Reg(pred(0)),
                set_op: PredSetOp::And,
                cmp_op: IntCmpOp::Lt,
                cmp_type: IntCmpType::I32,
                ex: false,
                srcs: [Src::from(gpr(2)), Src::from(gpr(3))],
                accum: SrcRef::True.into(),
                low_cmp: SrcRef::True.into(),
            }),
            bra,
        ];

        let (scheduled, _cycles) = sched_buffer(&sm, instrs);
        let out: Vec<Instr> = scheduled.collect();

        let iadd_pos = out
            .iter()
            .position(|i| matches!(i.op, Op::IAdd2(_)))
            .expect("IAdd2 present");
        let isetp_pos = out
            .iter()
            .position(|i| matches!(i.op, Op::ISetP(_)))
            .expect("ISetP present");
        let bra_pos = out
            .iter()
            .position(|i| matches!(i.op, Op::Bra(_)))
            .expect("Bra present");

        assert_eq!(bra_pos, out.len() - 1);
        assert!(iadd_pos < isetp_pos);
        assert!(
            bra_pos - isetp_pos >= 5,
            "ISetP must hoist ahead of independent FFMAs (got iadd={iadd_pos}, isetp={isetp_pos}, bra={bra_pos})"
        );
    }
}
