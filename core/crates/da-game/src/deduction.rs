//! 谁是卧底内核。
//!
//! 阶段机：`Reveal → Speak(轮询) → Vote →（平票则 Revote 一次）→ Eliminate → Speak …`
//!
//! 与 shedding 的差别只在于「没有牌」：词是一张私有牌，发牌、判定、投影各自走同一条路径。
//! `legal` 只读视图，房主和客户端调的是同一个函数（技术方案 §5.7）。

use crate::config::GameConfig;
use crate::engine::{self, Tie};
use crate::model::*;
use crate::rng::Stream;

#[derive(Debug, Default, Clone, Copy)]
pub struct DeductionKernel;

impl DeductionKernel {
    pub fn start(
        &self,
        cfg: &GameConfig,
        seats: &[SeatInfo],
        seed: &[u8; 32],
        match_id: &str,
    ) -> Result<DeductionState, RuleError> {
        let params = cfg
            .deduction_params()
            .map_err(|e| RuleError::Config(format!("{e:?}")))?;
        // v2 派生出来的配置会把胜负/平票/轮次带上（`deduction_rules`）；
        // 词表与角色表本身就在 v1 params 里。
        let rules = cfg.rules();
        let n = seats.len();
        if (n as u8) < cfg.players.min || (n as u8) > cfg.players.max {
            return Err(RuleError::Config(format!(
                "人数 {n} 不在 {}..={} 之间",
                cfg.players.min, cfg.players.max
            )));
        }
        for (i, s) in seats.iter().enumerate() {
            if s.seat as usize != i {
                return Err(RuleError::Config("座位号必须从 0 连续编号".into()));
            }
        }

        let pool = params.available_words();
        if pool.is_empty() {
            return Err(RuleError::Config("当前难度下没有可用的词".into()));
        }

        let mut stream = Stream::new(seed);

        // 词对：配置里每张牌是"两个面"，第 0 面平民、第 1 面卧底。
        let pair = pool[stream.below(pool.len() as u32) as usize].clone();

        // 角色：人数表来自配置，不满意才退回 v1 的 params。
        let (k, b) = (
            params.undercover_count(n as u8),
            params
                .blank_by_players
                .get(&n.to_string())
                .copied()
                .unwrap_or(0),
        );
        let (k, b) = (k as usize, b as usize);
        if k + b >= n {
            return Err(RuleError::Config("卧底 + 白板占满了所有座位".into()));
        }

        let mut ids: Vec<u8> = (0..n as u8).collect();
        stream.shuffle(&mut ids);
        let roles = engine::assign_roles(n as u8, k as u8, b as u8, &ids);
        let words: Vec<Option<String>> = roles
            .iter()
            .map(|r| match r {
                Role::Undercover => Some(pair.b.clone()),
                Role::Civilian => Some(pair.a.clone()),
                Role::Blank => None,
            })
            .collect();

        let host = seats.iter().find(|s| s.host).map(|s| s.seat).unwrap_or(0);
        let order = clockwise_from(n, host, None);

        Ok(DeductionState {
            match_id: match_id.to_string(),
            seats: seats.to_vec(),
            roles,
            words,
            pair,
            phase: Phase::Reveal,
            round: 1,
            seen: vec![false; n],
            order,
            turn_idx: 0,
            pending: vec![None; n],
            revote: false,
            tally: None,
            ballots: Vec::new(),
            eliminated: Vec::new(),
            revealed: Vec::new(),
            outcome: None,
            rules,
        })
    }

    /// 从视图算合法动作。房主和客户端调的是同一个函数，视图一样结果必然一样。
    pub fn legal(&self, _cfg: &GameConfig, view: &DeductionView) -> Vec<Action> {
        if !view.table.alive.contains(&view.seat) {
            return Vec::new();
        }
        match view.phase.kind.as_str() {
            "reveal" => {
                if view.me.seen {
                    Vec::new()
                } else {
                    vec![Action::Seen]
                }
            }
            "speak" => {
                if view.phase.speaker == Some(view.seat) {
                    vec![Action::SpeakDone]
                } else {
                    Vec::new()
                }
            }
            "vote" => {
                // 一票定生死：投出后不可改。否则最后投的人能看票数临场改票。
                if view.me.voted {
                    return Vec::new();
                }
                view.table
                    .alive
                    .iter()
                    .filter(|s| **s != view.seat)
                    .map(|s| Action::Vote { target: *s })
                    .collect()
            }
            _ => Vec::new(),
        }
    }

    pub fn apply(
        &self,
        cfg: &GameConfig,
        st: &mut DeductionState,
        seat: u8,
        act: &Action,
    ) -> Result<Vec<Event>, RuleError> {
        if seat as usize >= st.n() {
            return Err(RuleError::UnknownSeat);
        }
        let view = self.view(cfg, st, seat);
        if !view.table.alive.contains(&seat) {
            return Err(RuleError::Dead);
        }
        if !self.legal(cfg, &view).contains(act) {
            return Err(match st.phase {
                Phase::Reveal => RuleError::WrongPhase { want: "reveal" },
                Phase::Speak => RuleError::NotYourTurn,
                Phase::Vote => {
                    if view.me.voted {
                        RuleError::NotAllowed
                    } else {
                        RuleError::BadTarget
                    }
                }
                Phase::Settle => RuleError::WrongPhase { want: "settle" },
            });
        }

        let mut ev = Vec::new();
        match (st.phase, act) {
            (Phase::Reveal, Action::Seen) => {
                st.seen[seat as usize] = true;
                ev.push(Event::Seen { seat });
                if st.seen.iter().all(|s| *s) {
                    ev.push(Event::AllSeen);
                    st.phase = Phase::Speak;
                    st.turn_idx = 0;
                    if let Some(speaker) = st.order.first().copied() {
                        ev.push(Event::SpeakStart {
                            round: st.round,
                            speaker,
                        });
                    }
                }
            }
            (Phase::Speak, Action::SpeakDone) => {
                ev.push(Event::Spoke { seat });
                st.turn_idx += 1;
                if st.turn_idx >= st.order.len() {
                    begin_vote(st, false, &mut ev);
                } else {
                    let speaker = st.order[st.turn_idx];
                    ev.push(Event::SpeakStart {
                        round: st.round,
                        speaker,
                    });
                }
            }
            (Phase::Vote, Action::Vote { target }) => {
                if !st.is_alive(*target) || *target == seat {
                    return Err(RuleError::BadTarget);
                }
                st.pending[seat as usize] = Some(*target);
                let votes_in = st.votes_in();
                ev.push(Event::Voted { seat, votes_in });
                let alive = st.alive();
                if votes_in as usize == alive.len() {
                    // 票都进来了：把谁投给谁记下来，供各端画箭头、算票数。
                    st.ballots = alive
                        .iter()
                        .filter_map(|s| st.pending[*s as usize].map(|t| (*s, t)))
                        .collect();
                    let tally = tally_votes(st, &alive);
                    ev.push(Event::VotesRevealed {
                        tally: tally.clone(),
                    });
                    let max = tally.iter().map(|(_, c)| *c).max().unwrap_or(0);
                    let top: Vec<u8> = tally
                        .iter()
                        .filter(|(_, c)| *c == max)
                        .map(|(s, _)| *s)
                        .collect();
                    if top.len() == 1 {
                        eliminate(cfg, st, top[0], &mut ev);
                    } else if !st.revote && tie_allows_revote(cfg, st) {
                        st.revote = true;
                        st.pending = vec![None; st.n()];
                        st.tally = None;
                        ev.push(Event::Revote);
                        ev.push(Event::VoteStart {
                            round: st.round,
                            revote: true,
                        });
                    } else {
                        ev.push(Event::NoElimination);
                        next_round(cfg, st, None, &mut ev);
                    }
                }
            }
            _ => return Err(RuleError::NotAllowed),
        }
        Ok(ev)
    }

    /// 超时 / 托管时的代打。确定性：不引入随机，同一状态永远同一动作。
    pub fn auto(&self, _cfg: &GameConfig, st: &DeductionState, seat: u8) -> Action {
        match st.phase {
            Phase::Reveal => Action::Seen,
            Phase::Speak => Action::SpeakDone,
            Phase::Vote => {
                let target = st.alive().into_iter().find(|s| *s != seat).unwrap_or(seat);
                Action::Vote { target }
            }
            Phase::Settle => Action::Seen,
        }
    }

    pub fn view(&self, _cfg: &GameConfig, st: &DeductionState, seat: u8) -> DeductionView {
        let alive = st.alive();
        let spoken: Vec<u8> = if st.phase == Phase::Reveal {
            Vec::new()
        } else {
            st.order
                .iter()
                .take(st.turn_idx)
                .copied()
                .filter(|s| alive.contains(s))
                .collect()
        };
        DeductionView {
            seat,
            round: st.round,
            me: MeView {
                word: st.words.get(seat as usize).cloned().flatten(),
                role: st
                    .roles
                    .get(seat as usize)
                    .copied()
                    .unwrap_or(Role::Civilian),
                seen: st.seen.get(seat as usize).copied().unwrap_or(false),
                voted: st.pending.get(seat as usize).copied().flatten().is_some(),
            },
            phase: PhaseView {
                kind: match st.phase {
                    Phase::Reveal => "reveal",
                    Phase::Speak => "speak",
                    Phase::Vote => "vote",
                    Phase::Settle => "settle",
                }
                .to_string(),
                speaker: st.speaker(),
                votes_in: st.votes_in(),
                alive_count: alive.len() as u8,
                revote: st.revote,
                winner: st.outcome.as_ref().map(|o| o.winner),
                order: st.order.clone(),
            },
            table: TableView {
                seats: st
                    .seats
                    .iter()
                    .map(|s| SeatPublic {
                        seat: s.seat,
                        name: s.name.clone(),
                        host: s.host,
                        online: s.online,
                        alive: st.is_alive(s.seat),
                    })
                    .collect(),
                alive,
                spoken,
                tally: st.tally.clone(),
                ballots: st.ballots.clone(),
                eliminated: st.eliminated.clone(),
                // 结算了就把所有人的身份摊开，牌桌上能直接看到谁是卧底、谁是白板。
                revealed: if st.outcome.is_some() {
                    st.seats
                        .iter()
                        .map(|s| (s.seat, st.roles[s.seat as usize]))
                        .collect()
                } else {
                    st.revealed.clone()
                },
            },
        }
    }

    pub fn outcome(&self, st: &DeductionState) -> Option<Outcome> {
        st.outcome.clone()
    }
}

fn clockwise_from(n: usize, start: u8, alive: Option<&[u8]>) -> Vec<u8> {
    let mut out = Vec::with_capacity(n);
    for i in 0..n {
        let seat = ((start as usize + i) % n) as u8;
        if let Some(a) = alive {
            if !a.contains(&seat) {
                continue;
            }
        }
        out.push(seat);
    }
    out
}

fn tally_votes(st: &DeductionState, alive: &[u8]) -> Vec<(u8, u8)> {
    alive
        .iter()
        .map(|s| {
            let c = st.pending.iter().filter(|v| **v == Some(*s)).count() as u8;
            (*s, c)
        })
        .collect()
}

fn tie_allows_revote(cfg: &GameConfig, st: &DeductionState) -> bool {
    if let Some(rules) = &st.rules {
        return rules.tie == Tie::RevoteOnce;
    }
    cfg.phases
        .iter()
        .find(|p| p.kind == "vote")
        .map(|p| p.params.get("tie").and_then(|v| v.as_str()) == Some("revote_then_none"))
        .unwrap_or(true)
}

fn begin_vote(st: &mut DeductionState, revote: bool, ev: &mut Vec<Event>) {
    st.phase = Phase::Vote;
    st.revote = revote;
    st.pending = vec![None; st.n()];
    st.tally = None;
    st.ballots.clear();
    ev.push(Event::VoteStart {
        round: st.round,
        revote,
    });
}

fn eliminate(cfg: &GameConfig, st: &mut DeductionState, seat: u8, ev: &mut Vec<Event>) {
    let role = st.roles[seat as usize];
    st.eliminated.push(seat);
    st.revealed.push((seat, role));
    ev.push(Event::Eliminated { seat, role });

    let alive = st.alive();
    let uc = alive
        .iter()
        .filter(|s| st.roles[**s as usize].is_undercover_side())
        .count();
    let winner = match &st.rules {
        Some(rules) => rules.judge(uc, alive.len(), st.round as u32),
        None => {
            if uc * 2 >= alive.len() {
                Some(Side::Undercover)
            } else if uc == 0 {
                Some(Side::Civilian)
            } else {
                None
            }
        }
    };
    if let Some(winner) = winner {
        finish(st, winner, ev);
        return;
    }
    next_round(cfg, st, Some(seat), ev);
}

fn next_round(cfg: &GameConfig, st: &mut DeductionState, after: Option<u8>, ev: &mut Vec<Event>) {
    st.round += 1;
    let max_rounds = st
        .rules
        .as_ref()
        .map(|r| r.max_rounds)
        .filter(|v| *v > 0)
        .map(|v| v.min(u8::MAX as u32) as u8)
        .unwrap_or_else(|| {
            cfg.deduction_params()
                .map(|p| p.max_rounds)
                .unwrap_or(1)
                .max(1) as u8
        });
    if st.round > max_rounds {
        finish(st, Side::Civilian, ev);
        return;
    }
    let alive = st.alive();
    let start = match after {
        Some(seat) => ((seat as usize + 1) % st.n()) as u8,
        None => st
            .seats
            .iter()
            .find(|s| s.host)
            .map(|s| s.seat)
            .unwrap_or(0),
    };
    st.order = clockwise_from(st.n(), start, Some(&alive));
    st.turn_idx = 0;
    st.phase = Phase::Speak;
    st.pending = vec![None; st.n()];
    st.revote = false;
    st.tally = None;
    if let Some(speaker) = st.order.first().copied() {
        ev.push(Event::SpeakStart {
            round: st.round,
            speaker,
        });
    }
}

/// 把一个说不了话的人跳过：顺序指针往前挪一位，越界就进投票。
///
/// 说话人掉线后客户端不会再回 `SpeakDone`，内核也会拒收他的动作，
/// 房主侧只能直接改状态，否则整桌人在「听某人描述」上无限等下去。
pub fn skip_speaker(st: &mut DeductionState) -> Vec<Event> {
    let mut ev = Vec::new();
    if st.phase != Phase::Speak {
        return ev;
    }
    st.turn_idx += 1;
    if st.turn_idx >= st.order.len() {
        begin_vote(st, false, &mut ev);
    } else {
        let speaker = st.order[st.turn_idx];
        ev.push(Event::SpeakStart {
            round: st.round,
            speaker,
        });
    }
    ev
}

fn finish(st: &mut DeductionState, winner: Side, ev: &mut Vec<Event>) {
    st.phase = Phase::Settle;
    st.outcome = Some(Outcome {
        winner,
        pair: st.pair.clone(),
        rounds: st.round,
        civilians: st
            .seats
            .iter()
            .filter(|s| st.roles[s.seat as usize] == Role::Civilian)
            .map(|s| s.seat)
            .collect(),
        undercovers: st
            .seats
            .iter()
            .filter(|s| st.roles[s.seat as usize].is_undercover_side())
            .map(|s| s.seat)
            .collect(),
    });
    ev.push(Event::GameOver { winner });
}
