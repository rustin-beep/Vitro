// facts.mts —— 测试事实采集层（#273 存量 Go 重写批；原 facts.go，行为锚 =
// moonbit_fact_test / cargo_fact_test / const_audit_test 直译）。
// 把各防线的当前真值采进 reports/facts.json。
//
// 设计原则（与 Python 原型一致，此处为长期维护版）：
//  1. 不猜、不兜底：值只能来自产物文件或显式 --run。取不到记 unavailable 并附 how_to_get，
//     绝不用 0 或旧值兜底——兜底本身就是漂移来源。
//  2. 默认只读：默认只读已有产物，不触发任何防线执行。
//  3. 带溯源：每项记录 source / as_of / provenance。
//
// 迁移行为修正（2026-10-25，登记在案）：原 Go 版 --run 采集器的子进程命令
// （go run ./scripts/replay/replay_s1_s5.go 等 4 处）指向已迁 .mts 的旧路径，
// 实际恒 unavailable（死路径）——TS 版改跑现役 node 入口，--run 语义修复。
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { byteSort, goJSONMarshalIndent, goTrimSpace } from "../internal/text.mts";
import { ENSURE_FRESH_FAIL_MARKS } from "../internal/freshness.mts";

// ─── 数据结构 ────────────────────────────────────────────────────────────────

export interface Fact {
  value: number | null;
  // svalue：字符串常量真值（如 ABI 版本 "2.1.0"）。value/svalue 恰一者非零值；
  // 对账层按 Key 区分数字规则与常量规则。空串时序列化省略（Go omitempty）。
  svalue?: string;
  unit: string;
  source: string;
  provenance: string;
  as_of: string;
  status: string;
  note: string;
  how_to_get: string;
}

export interface GitInfo {
  rev: string;
  branch: string;
  dirty: boolean;
}

export interface FactsDoc {
  schema: string;
  generated_at: string;
  git: GitInfo;
  facts: Record<string, Fact>;
}

export const FACTS_SCHEMA = "vitro.facts.v1";

// ─── 基础设施 ────────────────────────────────────────────────────────────────

// goISO 复刻 Go `Format("2006-01-02T15:04:05-07:00")`（本地时区 + 数值偏移）。
function goISO(d: Date): string {
  const pad = (n: number): string => String(n).padStart(2, "0");
  const off = -d.getTimezoneOffset();
  const sign = off >= 0 ? "+" : "-";
  const oh = Math.floor(Math.abs(off) / 60);
  const om = Math.abs(off) % 60;
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}` +
    `T${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}` +
    `${sign}${pad(oh)}:${pad(om)}`;
}

export function nowISO(): string {
  return goISO(new Date());
}

export function gitInfo(root: string): GitInfo {
  const run = (args: string[]): string => {
    const r = spawnSync("git", ["-C", root, ...args], { encoding: "utf8" });
    if (r.error || r.status !== 0) return "";
    return goTrimSpace(r.stdout ?? "");
  };
  let rev = run(["rev-parse", "--short", "HEAD"]);
  if (rev === "") rev = "unknown";
  let branch = run(["rev-parse", "--abbrev-ref", "HEAD"]);
  if (branch === "") branch = "unknown";
  return { rev, branch, dirty: run(["status", "--short"]) !== "" };
}

export function okFact(v: number, unit: string, source: string, provenance: string, asOf: string): Fact {
  return {
    value: v, svalue: undefined, unit, source, provenance,
    as_of: asOf, status: "ok", note: "", how_to_get: "",
  };
}

export function unavail(unit: string, source: string, howToGet: string, note: string): Fact {
  return {
    value: null, svalue: undefined, unit, source, provenance: "none",
    as_of: "", status: "unavailable", note, how_to_get: howToGet,
  };
}

export function mtimeISO(p: string): string {
  let st: fs.Stats;
  try {
    st = fs.statSync(p);
  } catch {
    return "";
  }
  return goISO(st.mtime);
}

// ─── 采集器：失败台账活跃条目（解析 md，零副作用）──────────────────────────

const RE_ACTIVE_SECTION = /^#{2}\s+.*?(KNOWN_FAILURE|KNOWN_DIVERGENCE|KNOWN_LIMITATION)/i;
const RE_ENTRY = /^#{3}\s+/;
const RE_SECTION = /^#{2}\s+/;
const RE_RESOLVED = /已修复|FIXED|RESOLVED|不再失败|no longer fails/i;
const RE_TABLE_DIV = /^\|[-:|\s]+\|$/;

export function countActiveEntries(p: string): { n: number; ok: boolean } {
  let b: string;
  try {
    b = fs.readFileSync(p, "utf8");
  } catch {
    return { n: 0, ok: false };
  }
  let count = 0;
  let inActive = false;
  let inTable = false;
  for (const raw of b.split("\n")) {
    const s = goTrimSpace(raw.endsWith("\r") ? raw.slice(0, -1) : raw);
    if (RE_SECTION.test(s)) {
      inActive = RE_ACTIVE_SECTION.test(s);
      inTable = false;
      continue;
    }
    if (!inActive) continue;
    if (RE_ENTRY.test(s)) {
      if (!RE_RESOLVED.test(s)) count++;
      inTable = false;
      continue;
    }
    if (RE_TABLE_DIV.test(s)) {
      inTable = true;
      continue;
    }
    if (inTable && s.startsWith("|") && s.endsWith("|")) {
      if (!RE_RESOLVED.test(s)) count++;
      continue;
    }
    if (s !== "" && !s.startsWith("|")) {
      inTable = false;
    }
  }
  return { n: count, ok: true };
}

function collectFailureLedgers(root: string, facts: Record<string, Fact>): void {
  for (const m of [
    { key: "e2e_failures_active", file: "E2E_FAILURES.md" },
    { key: "cpp_failures_active", file: "CPP_FAILURES.md" },
  ]) {
    const rel = "native/tests/" + m.file;
    const p = path.join(root, "native", "tests", m.file);
    const r = countActiveEntries(p);
    if (r.ok) {
      facts[m.key] = okFact(r.n, "条", rel, "parse_markdown", mtimeISO(p));
    } else {
      facts[m.key] = unavail("条", rel, "确认 " + rel + " 是否存在", "");
    }
  }
}

// ─── 采集器：用例目录计数（磁盘真值，零副作用）──────────────────────────────

function collectCaseDirs(root: string, facts: Record<string, Fact>): void {
  // 按用例扩展名计数：.in（stdin 伴生输入）与 .h（被 include 的辅助头）
  // 不是用例。曾按"非目录文件"计数，knr 的 29 个 .in、baseline 的 4 个 .h
  // 全被计入（knr 报 110 而实际 69 个 .c）——事实台账失真。
  for (const m of [
    // cpp_e2e_cases 键退役（C1 卫生批 2026-11-13）：corpus/cpp 83 例全仓零
    // 消费（CI/防线零引用），键名「e2e」虚指对拍面——退役进 audit
    // RETIRED_KEYS；桶本体原地保留（deferred 标注见 corpus/cpp/README.md）。
    { key: "c_e2e_baseline_cases", sub: "baseline", ext: ".c" },
    { key: "c_e2e_gap_cases", sub: "gap", ext: ".c" },
    { key: "c_e2e_knr_cases", sub: "knr", ext: ".c" },
    { key: "c_e2e_leetcode_cases", sub: "leetcode", ext: ".c" },
    // chibicc_port（#437 入库批·审阅 P2-2 2026-11-04）：外部基准桶计数键——
    // 桶被删/改名/截断的机判通道（llm_scale 缺键为既有缺口，本批不扩）
    { key: "c_e2e_chibicc_port_cases", sub: "chibicc_port", ext: ".c" },
  ]) {
    const rel = "corpus/" + m.sub + "/";
    const d = path.join(root, "corpus", m.sub);
    let ents: fs.Dirent[];
    try {
      ents = fs.readdirSync(d, { withFileTypes: true });
    } catch {
      facts[m.key] = unavail("用例", rel, "确认目录 " + rel + " 是否存在", "");
      continue;
    }
    let n = 0;
    for (const e of ents) {
      if (!e.isDirectory() && e.name.endsWith(m.ext)) n++;
    }
    // as_of 取**采集时刻**，不是目录 mtime：目录计数是"此刻磁盘状态的快照"，
    // 每次运行都重新数，不存在"陈旧"概念（用 mtime 会把"长期无增删"误判超龄）。
    facts[m.key] = okFact(n, "用例", rel, "count_dir", nowISO());
  }
}

// ─── 采集器：常量真值（读源码，零副作用）────────────────────────────────────

// collectRehostDispatch（REHOST 批 4b-3，2026-11-15）：dispatch 载体三方
// 对拍闸的禁译覆盖率——静态读 scripts/wasmenc_dispatchdiff/coverage.json
// （闸每轮重写、随批提交；dispatchdiff 全量跑 ~1 分钟不进 facts --run
// 关键路径）。设计单 §3.2 批 4′ 验收面④「禁译覆盖率入 facts」的落点：
// 跳过须登记非静默（zombie 同律——callhost/unsupported 桶数即登记面）。
function collectRehostDispatch(root: string, facts: Record<string, Fact>): void {
  const p = path.join(root, "scripts/wasmenc_dispatchdiff/coverage.json");
  let doc: {
    as_of?: string;
    totals?: Record<string, number>;
    paired?: number;
    red?: number;
  };
  try {
    doc = JSON.parse(fs.readFileSync(p, "utf8")) as typeof doc;
  } catch {
    facts["rehost_dispatch_dualrun"] = unavail(
      "例", "scripts/wasmenc_dispatchdiff/coverage.json",
      "node scripts/wasmenc_dispatchdiff/main.mts（闸跑完落盘、随批提交）",
      "coverage.json 缺失或不可解析",
    );
    return;
  }
  const t = doc.totals ?? {};
  // PR #526 审阅 P3：coverage 缺 as_of 时用固定哨兵而非采集时刻——
  // nowISO() 会造成每次运行都不同的漂移性事实值
  const asOf = doc.as_of ?? "unknown";
  facts["rehost_dispatch_dualrun"] = okFact(
    doc.paired ?? 0, "例", "scripts/wasmenc_dispatchdiff（三方对拍一致）", "count_gate", asOf,
  );
  // 批 4′（2026-11-16）桶细分连坐：callhost 总桶退役 → stdin/vfs/callback/
  // va 四分组桶 + badreturn（块图会合分歧——批 4″ 收口登记）；wt_pending
  // = host 例 wasmtime 臂回接挂账数（批 4″）
  const callhostSum =
    (t.callhost_stdin ?? 0) + (t.callhost_vfs ?? 0) +
    (t.callhost_callback ?? 0) + (t.callhost_va ?? 0) + (t.callhost_other ?? 0);
  facts["rehost_dispatch_skip_callhost"] = okFact(
    callhostSum, "例", "scripts/wasmenc_dispatchdiff（禁译分组：stdin/vfs/callback/va）", "count_gate", asOf,
  );
  facts["rehost_dispatch_badreturn"] = okFact(
    t.badreturn ?? 0, "例", "scripts/wasmenc_dispatchdiff（块图多前驱会合分歧——批 4″ 收口）", "count_gate", asOf,
  );
  facts["rehost_dispatch_wt_pending"] = okFact(
    t.wt_pending ?? 0, "例", "scripts/wasmenc_dispatchdiff（host 例 wasmtime 臂回接挂账——批 4″）", "count_gate", asOf,
  );
  facts["rehost_dispatch_skip_unsupported"] = okFact(
    t.unsupported ?? 0, "例", "scripts/wasmenc_dispatchdiff（变参/wide-param/CallPtr 等静态不可展开）", "count_gate", asOf,
  );
}

// collectOpcodeVariants（#534 门面数字真值键，2026-11-16）：README/moon.mod
// 的「153 opcode」长期人肉同步必漂（#533 三族 stale 实锤）——本键把 opcode
// 变体数纳入 facts --strict 对账。静态扫 enum OpCode 块（源码即真值）；
// 与 opcode_wbtest 的 from_u8 0..255 全空间命中数（154）同源互证。
export function collectOpcodeVariants(root: string, facts: Record<string, Fact>): void {
  const rel = "moonbit/opcode/opcode.mbt";
  let src: string;
  try {
    src = fs.readFileSync(path.join(root, rel), "utf8");
  } catch {
    facts["opcode_variants"] = unavail("条", rel, "确认 " + rel + " 存在", "opcode.mbt 缺失");
    return;
  }
  const m = src.match(/pub\(all\) enum OpCode \{([\s\S]*?)\n\}/);
  if (m === null) {
    facts["opcode_variants"] = unavail(
      "条", rel, "enum 块须为 `pub(all) enum OpCode { ... }` 形态", "枚举块匹配失败（形态变更须同步采集器）",
    );
    return;
  }
  const n = [...m[1]!.matchAll(/^ {2}([A-Z][A-Za-z0-9]*)[ \t\r]*$/gm)].length;
  facts["opcode_variants"] = okFact(
    n, "条", rel + "（enum OpCode 变体；wbtest from_u8 全空间命中同数）", "source_scan", nowISO(),
  );
}

// collectDiagCodeCount（#534）：诊断码数真值——error_codes.json 的 arms
// 排除 Unknown（错误码 0 不是诊断码）。数据源 = gen_diag 输入，生成物
// moonbit/diag/error_code_gen.mbt 的枚举变体同数。
export function collectDiagCodeCount(root: string, facts: Record<string, Fact>): void {
  const rel = "scripts/moonbit/diagnostics_data/error_codes.json";
  let doc: { arms?: { name?: string; code?: number }[] };
  try {
    doc = JSON.parse(fs.readFileSync(path.join(root, rel), "utf8")) as typeof doc;
  } catch {
    facts["diag_code_count"] = unavail("个", rel, "确认 " + rel + " 存在且可解析", "error_codes.json 缺失或不可解析");
    return;
  }
  const arms = doc.arms ?? [];
  const n = arms.filter((a) => a.name !== "Unknown").length;
  facts["diag_code_count"] = okFact(
    n, "个", rel + "（arms 排除 Unknown；即 ErrorCode 变体数 - 1）", "source_scan", nowISO(),
  );
}

// collectTeachingCardCount（#541 审阅 P2-3，2026-11-17）：教学卡片数真值——
// catalog.json entries 条数（= gen_diag 输入，仓内单源）。同族第四族：原
// diag 规则 exclude 含「卡片」，包表行整行豁免导致该数字永久无闸，README 两处
// 各写各的（115 cards / 117 条）且都与真值不符。
export function collectTeachingCardCount(root: string, facts: Record<string, Fact>): void {
  const rel = "scripts/moonbit/diagnostics_data/catalog.json";
  let doc: { entries?: unknown[] };
  try {
    doc = JSON.parse(fs.readFileSync(path.join(root, rel), "utf8")) as typeof doc;
  } catch {
    facts["teaching_card_count"] = unavail("条", rel, "确认 " + rel + " 存在且可解析", "catalog.json 缺失或不可解析");
    return;
  }
  const entries = doc.entries;
  if (!Array.isArray(entries)) {
    facts["teaching_card_count"] = unavail(
      "条", rel, "entries 须为数组", "entries 形态变更（非数组，采集器须同步）",
    );
    return;
  }
  facts["teaching_card_count"] = okFact(
    entries.length, "条", rel + "（entries 条数；gen_diag 的 EXPECTED_CATALOG 同源）", "source_scan", nowISO(),
  );
}

// collectAbiVersion 采集 C ABI 版本真值。唯一来源曾是
// native/src/capi/first_batch.rs 的 VITRO_ABI_VERSION 常量——文档里的
// 版本号一律不是真相（M13 实证：代码 2.1.0 时仍有多份文档写 1.2.0/2.0.0）。
export function collectAbiVersion(root: string, facts: Record<string, Fact>): void {
  // 工序④删区（2026-10-05）：ABI 真值源（Rust first_batch.rs）随区删除——
  // C ABI 已随 F-5 裁撤，常量退役（文档历史句豁免）。
  facts["abi_version"] = unavail("版本", "native/（已删除）", "Rust 区已退役（2026-10-05）", "真值源退役");
}

// ─── 采集器：MoonBit 建包状态（扫目录 / 读 moon.mod，零副作用）──────────────

// collectMoonbitPackages 采集 MoonBit 活跃区的建包状态（2026-09-28，包切分
// 分层图防漂移批）：
//   - moonbit_built_packages：moonbit/ 下所有含 moon.pkg 的目录（仓库相对
//     路径，/ 分隔；_build 与 .mooncakes 排除）——"包已建成"的唯一机械判据；
//   - moonbit_engine_version：moonbit/moon.mod 的 version 字段。
// 均为 SValue 条目（value=null），天然不参与超龄降级；缺文件记 unavailable
// 不兜底。
export function collectMoonbitPackages(root: string, facts: Record<string, Fact>): void {
  const pkgs: string[] = [];
  let walkErr: string | null = null;
  const base = path.join(root, "moonbit");
  // Go filepath.WalkDir 等价：字节序遍历 + 目录级排除。
  const walk = (dir: string): void => {
    let ents: fs.Dirent[];
    try {
      ents = fs.readdirSync(dir, { withFileTypes: true });
    } catch (e) {
      if (dir === base) walkErr = (e as Error).message;
      return;
    }
    for (const name of byteSort(ents.map((x) => x.name))) {
      const ent = ents.find((x) => x.name === name)!;
      const p = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        if (ent.name === "_build" || ent.name === ".mooncakes") continue; // 构建产物 / 依赖安装目录
        walk(p);
        continue;
      }
      if (ent.name === "moon.pkg" || ent.name === "moon.pkg.json") {
        pkgs.push(relOf(root, path.dirname(p)));
      }
    }
  };
  const howPkgs = "扫 moonbit/ 下含 moon.pkg 的目录（排除 _build / .mooncakes）";
  if (!fs.existsSync(base)) {
    walkErr = "moonbit/ 目录不存在";
  } else {
    walk(base);
  }
  if (walkErr !== null) {
    facts["moonbit_built_packages"] = unavail("包", "moonbit/", howPkgs, walkErr);
  } else if (pkgs.length === 0) {
    facts["moonbit_built_packages"] = unavail("包", "moonbit/", howPkgs, "未找到任何 moon.pkg（目录形态变更？）");
  } else {
    facts["moonbit_built_packages"] = {
      value: null, svalue: byteSort(pkgs).join(" "), unit: "包",
      source: "moonbit/（moon.pkg 目录扫描）", provenance: "fs_scan",
      as_of: nowISO(), status: "ok", note: "", how_to_get: "",
    };
  }

  const rel = "moonbit/moon.mod";
  const p = path.join(root, "moonbit", "moon.mod");
  const howVer = "读 " + rel + " 的 version 字段";
  let b: string;
  try {
    b = fs.readFileSync(p, "utf8");
  } catch {
    facts["moonbit_engine_version"] = unavail("版本", rel, howVer, "文件缺失");
    return;
  }
  const m = RE_MOON_MOD_VERSION.exec(b);
  if (m === null) {
    facts["moonbit_engine_version"] = unavail("版本", rel, howVer, "未解析到 version 字段（形态变更？）");
    return;
  }
  facts["moonbit_engine_version"] = {
    value: null, svalue: m[1]!, unit: "版本", source: rel,
    provenance: "read_const", as_of: mtimeISO(p), status: "ok", note: "", how_to_get: "",
  };
}

const RE_MOON_MOD_VERSION = /^[ \t]*version[ \t]*=[ \t]*"([^"]+)"/m;

function relOf(root: string, p: string): string {
  return path.relative(root, p).replaceAll("\\", "/");
}

// ─── 采集器：需执行类（--run / --run-slow 才启用）───────────────────────────

// goParseDuration 复刻 Go time.ParseDuration 的常用面（ns/us/µs/ms/s/m/h 序列）。
export function goParseDuration(s: string): number | null {
  if (s === "" || s === "0") return s === "0" ? 0 : null;
  let neg = false;
  let body = s;
  if (body.startsWith("-") || body.startsWith("+")) {
    neg = body.startsWith("-");
    body = body.slice(1);
  }
  if (body === "0") return 0;
  const unitMs: Record<string, number> = { ns: 1e-6, us: 1e-3, "µs": 1e-3, ms: 1, s: 1e3, m: 6e4, h: 36e5 };
  let total = 0;
  let rest = body;
  while (rest.length > 0) {
    const m = /^([0-9]+(?:\.[0-9]+)?)(ns|us|µs|ms|s|m|h)/.exec(rest);
    if (m === null) return null;
    const v = Number.parseFloat(m[1]!);
    if (Number.isNaN(v)) return null;
    total += v * unitMs[m[2]!]!;
    rest = rest.slice(m[0].length);
  }
  return neg ? -total : total;
}

// goDurationString 复刻 Go time.Duration.String()：>1s 时按 h/m/s 分段，
// 高段出现后低段**总是打印**（168h → "168h0m0s"、30m → "30m0s"、5s → "5s"）；
// <1s 退化 ms/µs/ns 面（本工具 max-age 以 h/m 计）。
export function goDurationString(ms: number): string {
  if (ms === 0) return "0s";
  const sign = ms < 0 ? "-" : "";
  let v = Math.abs(ms);
  if (v < 1) return sign + v + "ms";
  if (v < 1000) return sign + (v * 1000) + "µs";
  if (v < 60_000) {
    return sign + v / 1000 + "s";
  }
  const h = Math.floor(v / 36e5);
  v -= h * 36e5;
  const m = Math.floor(v / 6e4);
  v -= m * 6e4;
  const s = v / 1000;
  if (h > 0) return sign + `${h}h${m}m${s}s`;
  return sign + `${m}m${s}s`;
}

interface RunResult {
  out: string;
  code: number;
  ok: boolean;
}

function runCmd(root: string, timeoutMs: number, ...args: string[]): RunResult {
  return runCmdEnv(root, timeoutMs, {}, ...args);
}

// runCmdEnv：带附加环境变量的执行（#308 2026-10-26——native 口径采集须
// MOON_CC=clang，纪律 11：Windows 裸探测绑 MSVC 撞 moon#2254 分钟级链接
// 悬崖）。env 覆盖叠加于 process.env 之上。
function runCmdEnv(root: string, timeoutMs: number, env: NodeJS.ProcessEnv, ...args: string[]): RunResult {
  const r = spawnSync(args[0]!, args.slice(1), {
    cwd: root,
    timeout: timeoutMs,
    encoding: "utf8",
    maxBuffer: 256 * 1024 * 1024,
    stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, ...env },
  });
  // Go runCmd：Start 失败 → ok=false；超时 kill → ok=false；Wait err 且非
  // ExitError → code=-1。spawnSync 的 error（ENOENT/超时 killed）映射 ok=false。
  if (r.error !== undefined && (r.error as NodeJS.ErrnoException).code !== undefined && r.status === null) {
    return { out: (r.stdout ?? "") + (r.stderr ?? ""), code: -1, ok: false };
  }
  if (r.status === null) {
    return { out: (r.stdout ?? "") + (r.stderr ?? ""), code: -1, ok: false };
  }
  return { out: (r.stdout ?? "") + (r.stderr ?? ""), code: r.status, ok: true };
}

// tailLines：采集失败 stderr 诊断用——输出末 3 行压一行（PR #339 审阅 P3-4）。
function tailLines(out: string): string {
  const lines = out.trimEnd().split("\n");
  return lines.slice(-3).join(" | ").slice(0, 200);
}

// artifactMissingNote（#483，2026-11-05；PR #487 审阅 P3-2/P3-3/P3-4 处置）：
// replay/serve_smoke 共用的 ensureFresh（scripts/internal/freshness.mts）三种
// 「环境前置未就绪」die（产物缺失/构建失败/构建成功仍缺失）检测——命中时
// 采集失败的 note 透传显式前置文案，把环境前置缺失与真防线红在文案上分开
// （修前形态：note 只有「未解析到汇总行（exit=1）」，前置因埋在子脚本
// 输出里不透传，--strict 判红后易误诊为防线红，issue #483 实录）。
// 判别标记单源 = ENSURE_FRESH_FAIL_MARKS（freshness 导出，die 文案以常量
// 引用拼装——文案改动编译期跟动，防手写字面量脱钩 fail-open）。
// 修复命令从 die 行「——先跑 …」段动态提取（P3-2：wasm 臂同一
// ensureFresh 的命令是 gateway/wasm 构建，不硬编码 native cmd/serve）；
// 无命令段的形态（构建失败/仍缺失）用通用前置文案。未命中返回 null
// （真防线红形态，不得误标为环境问题——反向遮蔽比原病更糟）。
export function artifactMissingNote(out: string): string | null {
  const line = out.split("\n").find((l) =>
    ENSURE_FRESH_FAIL_MARKS.some((m) => l.includes(m))
  );
  if (line === undefined) return null;
  const trimmed = line.trim();
  const run = /——先跑 (cd moonbit && moon .+?)(?:（|\s*\||$)/.exec(trimmed);
  const head = run !== null
    ? "前置缺失：先跑 " + run[1]!.trim() + "（见 issue #483）"
    : "前置缺失：构建产物前置未就绪（见 issue #483）";
  return head + "｜子脚本输出：" + trimmed;
}

export function collectReplay(root: string, facts: Record<string, Fact>): void {
  const how = "node scripts/replay/replay_s1_s5.mts -moonbit --anchor <short-hash>";
  // 2026-10-25 #307 P2-2 连坐：Go 版裸调（无臂实参）在 rust 臂退役后恒 exit 2
  // （用法错）——现役须显式 -moonbit（native cmd/serve 臂，需先构建产物）。
  const r = runCmd(root, 5 * 60_000, "node", "scripts/replay/replay_s1_s5.mts", "-moonbit");
  // PR #339 审阅 P3-4（2026-10-27）：失败可观测——note 只进 facts.json 对
  // CI 日志不可见（「真值永久缺位」病族的静默面），stderr 补打原因+输出尾。
  if (!r.ok) {
    console.error(`[facts] replay_assertions 采集失败：node 不可用或超时——${firstLine(r.out)}`);
    facts["replay_assertions"] = unavail("条", "scripts/replay/replay_s1_s5.mts", how, "node 不可用或超时");
    return;
  }
  const m = /断言总数:\s*(\d+)/.exec(r.out);
  if (m !== null) {
    const n = Number.parseInt(m[1]!, 10);
    const f = okFact(n, "条", "scripts/replay/replay_s1_s5.mts", "run", nowISO());
    f.note = `exit=${r.code}`;
    facts["replay_assertions"] = f;
  } else {
    // #483：产物前置缺失（ensureFresh die 形态）透传为显式文案——与真防线红
    // 在 note/stderr 双面分开；未命中保持原「未解析到汇总行」形态。
    const missing = artifactMissingNote(r.out);
    if (missing !== null) {
      console.error(`[facts] replay_assertions 采集失败（非防线红）：${missing}`);
      facts["replay_assertions"] = unavail("条", "scripts/replay/replay_s1_s5.mts", how, missing);
    } else {
      console.error(`[facts] replay_assertions 采集失败：未解析到汇总行（exit=${r.code}）——输出尾：${tailLines(r.out)}`);
      facts["replay_assertions"] = unavail("条", "scripts/replay/replay_s1_s5.mts", how,
        `未解析到汇总行（exit=${r.code}）`);
    }
  }
}

function collectServeSmoke(root: string, facts: Record<string, Fact>): void {
  // `断言数:` 自报行格式是本采集器的锚。
  const rel = "scripts/serve_smoke（TS 驱动）";
  // 2026-10-25 #307 P2-2 连坐：与 replay 同因——rust 臂退役后裸调恒用法错，
  // 现役须显式 -moonbit（需先构建 release cmd/vitro 产物）。
  const how = "node scripts/serve_smoke/main.mts -moonbit（需先构建 release cmd/vitro）";
  const r = runCmd(root, 5 * 60_000, "node", "scripts/serve_smoke/main.mts", "-moonbit");
  // PR #339 审阅 P3-4：同 replay——stderr 补打原因（fail loud 可观测）。
  if (!r.ok) {
    console.error(`[facts] serve_smoke_assertions 采集失败：超时或 node 不可用——${firstLine(r.out)}`);
    facts["serve_smoke_assertions"] = unavail("项", rel, how, "超时或 node 不可用");
    return;
  }
  const m = /断言数:\s*(\d+)/.exec(r.out);
  if (m !== null) {
    const n = Number.parseInt(m[1]!, 10);
    const f = okFact(n, "项", rel, "run", nowISO());
    f.note = `exit=${r.code}`;
    facts["serve_smoke_assertions"] = f;
  } else {
    // #483：同 replay——前置缺失透传（两子脚本共用 ensureFresh die 形态）。
    const missing = artifactMissingNote(r.out);
    if (missing !== null) {
      console.error(`[facts] serve_smoke_assertions 采集失败（非防线红）：${missing}`);
      facts["serve_smoke_assertions"] = unavail("项", rel, how, missing);
    } else {
      console.error(`[facts] serve_smoke_assertions 采集失败：脚本未自报断言总数（exit=${r.code}）——输出尾：${tailLines(r.out)}`);
      facts["serve_smoke_assertions"] = unavail("项", rel, how, "脚本未自报断言总数");
    }
  }
}

export function collectCargoTest(root: string, facts: Record<string, Fact>): void {
  const how = "cargo test --workspace --all-features";
  const r = runCmd(root, 30 * 60_000, "cargo", "test", "--workspace", "--all-features");
  if (!r.ok) {
    facts["cargo_test_passed"] = unavail("用例", "cargo test", how, "超时或 cargo 不可用");
    return;
  }
  collectCargoTestFromOutput(r.out, r.code, "cargo test", "run", facts);
}

// collectCargoTestFromLog 从 CI 已落盘的 cargo test 输出解析真值（M15 接线：
// CI 里 cargo test 步骤 tee 日志后，facts 无需重跑 30 分钟的测试即可取得
// 新鲜真值）。日志缺失时记 unavailable，不兜底。
export function collectCargoTestFromLog(root: string, logPath: string, facts: Record<string, Fact>): void {
  const how = "cargo test --workspace --all-features 2>&1 | tee " + logPath + "（CI 已执行）";
  let b: string;
  try {
    b = fs.readFileSync(path.join(root, ...logPath.split("/")), "utf8");
  } catch {
    facts["cargo_test_passed"] = unavail("用例", logPath, how, "日志缺失");
    facts["cargo_test_suites"] = unavail("个", logPath, how, "日志缺失");
    return;
  }
  collectCargoTestFromOutput(b, 0, logPath, "parse_ci_log", facts);
}

export function collectCargoTestFromOutput(out: string, code: number, source: string, provenance: string, facts: Record<string, Fact>): void {
  let passed = 0;
  for (const m of out.matchAll(/test result: ok\.\s+(\d+) passed/g)) {
    passed += Number.parseInt(m[1]!, 10);
  }
  if (passed > 0) {
    const f = okFact(passed, "用例", source, provenance, nowISO());
    f.note = `exit=${code}`;
    facts["cargo_test_passed"] = f;
  } else {
    facts["cargo_test_passed"] = unavail("用例", source, "cargo test --workspace --all-features",
      "未解析到 test result 行");
  }
  const n = [...out.matchAll(/Running .*target[\\/]debug[\\/]deps[\\/]/g)].length;
  if (n > 0) {
    facts["cargo_test_suites"] = okFact(n, "个", source, provenance, nowISO());
  } else {
    // 必须与 passed 对称地写 unavailable：沿用逻辑（collectAll）只接
    // "键存在且 unavailable"的条目——解析失败时若整个不写键，CI 形态
    // （--cargo-log）采到的套件数会在下一次日常运行落盘时被无声丢弃
    // （2026-09-22 实测踩坑，J9 锚 cargo_fact_test）。
    facts["cargo_test_suites"] = unavail("个", source, "cargo test --workspace --all-features",
      "未解析到 Running tests 行");
  }
}

// collectMoonbit 采集 MoonBit 活跃区（moonbit/ workspace）的测试真值
// （T6，2026-09-19）：键空间独立（moonbit_* 前缀）。需 --run 才执行
// （moon 工具链依赖）；解析失败记 unavailable 不兜底。
export function collectMoonbit(root: string, facts: Record<string, Fact>): void {
  const how = "cd moonbit && moon test";
  let r = runCmd(path.join(root, "moonbit"), 5 * 60_000, "moon", "test");
  // PR #457 审阅 P3 处置：偶发一条失败先重跑一次再判（真 flaky 二连败则由
  // 解析层记 unavailable——真值只采绿运行，flaky 红面在采集侧消解）
  if (r.ok && /failed: [1-9]/.test(r.out)) {
    r = runCmd(path.join(root, "moonbit"), 5 * 60_000, "moon", "test");
  }
  if (!r.ok) {
    facts["moonbit_test_passed"] = unavail("用例", "moonbit/（moon test）", how, "超时或 moon 不可用");
  } else {
    collectMoonbitFromOutput(r.out, r.code, facts);
  }
  // #308（2026-10-26）：native 口径全量测试数（裸 + native-only 包
  // fs/gateway/cli）——moonbit/README 的 `--target native` 全量句机判锚，
  // 多 PR 计数冲突的解法从「双口径实测 ≈10 分钟」降为「改数+闸逼真值」。
  // 独立键独立采集（裸失败不阻断）；MOON_CC 照纪律 11——B3 批（2026-11-02，
  // 审阅 v2 M37 D-6）平台分叉：Windows 的 `moon test --target native` 走
  // debug 档＝direct-object 新 native 后端（moon 显式 opt_level==Debug 路由，
  // 官方有意设计）、`clang` 非 cl 兼容驱动被**忽略**整图回落 MSVC（警告原文
  // 见 testcount/main.mts runMoonTest 注），须 cl 兼容驱动或 MOONBIT_NEW_NATIVE=0；
  // 非 Windows 沿用 clang。release 档（legacy
  // GeneratedC 后端）不受影响。
  // （2026-11-09 勘误：原「build 面不受影响」系采样偏差——分界是 debug/release
  // 档而非命令面，moon 0.1.20261104 八臂矩阵复核，见 moonbit/AGENTS.md 陷阱 43。）
  // （2026-11-09 再勘：win32 臂原「裸名 clang-cl」被 moon 静默解析成发现的
  // cl.exe——0 警告假绿（moon#2480，obj 指纹实锤），实编身份失真；改走
  // MOONBIT_NEW_NATIVE=0 关直连后端 + 裸 clang，与 Linux/CI 臂同编译器。）
  // #298（2026-10-27）：超时 5min→15min——native 全量实测 ≈10 分钟
  // （#308 批自注），5min 常态超时 ⇒ unavailable ⇒ strict 待采集即红
  // （#298 判定器）会永红；15min 为冷机余量。
  // （原「Go 回退面不含本键」注随 Go 版双轨收口删除——2026-11 审阅 v2 A6 批。）
  const ccN = "clang";
  const envN = process.platform === "win32" ? { MOON_CC: ccN, MOONBIT_NEW_NATIVE: "0" } : { MOON_CC: ccN };
  const howN = `cd moonbit && MOON_CC=${ccN}${process.platform === "win32" ? " MOONBIT_NEW_NATIVE=0" : ""} moon test --target native`;
  let rN = runCmdEnv(path.join(root, "moonbit"), 15 * 60_000, envN, "moon", "test", "--target", "native");
  // 同裸口径：偶发失败先重跑一次（见上方注）
  if (rN.ok && /failed: [1-9]/.test(rN.out)) {
    rN = runCmdEnv(path.join(root, "moonbit"), 15 * 60_000, envN, "moon", "test", "--target", "native");
  }
  if (!rN.ok) {
    facts["moonbit_test_passed_native"] = unavail("用例", "moonbit/（moon test --target native）", howN, "超时或 moon 不可用");
    return;
  }
  collectMoonbitNativeFromOutput(rN.out, rN.code, facts);
}

// collectMoonbitCheckWarnings（B3 台账机制，2026-11-13）：moon check
// --target all 的独立 warning 条数——手册「余额 34」硬数字失真（master
// 实测 98；两轮评审各时点 80/98，批合入不清 warning 的活性缺口）后的
// 止涨机制：计数入 facts + 台账文档裸数字声明对账（涨=漂移红=须归因
// 清点入 docs/current/07-质量与裁定/moon-check-warning台账.md）。
// 计数口径（实测踩坑，J9 锚双埋雷）：同一 warning 两行呈现——码行
// `Warning: [NNNN]` + 块内助记行 `Warning (name)`——只计助记形（裸
// grep 'Warning' 双计 196 vs 真值 98）；无 Finished 行（SIGPIPE/截断
// 形态，工具陷阱 9 同族）与 code≠0（类型红输出计数非同口径面）均
// unavailable 不采。
export function collectMoonbitCheckWarnings(root: string, facts: Record<string, Fact>): void {
  const how = "cd moonbit && moon check --target all";
  const r = runCmd(path.join(root, "moonbit"), 10 * 60_000, "moon", "check", "--target", "all");
  if (!r.ok) {
    facts["moonbit_check_warnings"] = unavail("条", "moonbit/（moon check --target all）", how, "超时或 moon 不可用");
  } else {
    collectMoonbitCheckWarningsFromOutput(r.out, r.code, facts);
  }
}

export function collectMoonbitCheckWarningsFromOutput(out: string, code: number, facts: Record<string, Fact>): void {
  const how = "cd moonbit && moon check --target all";
  if (code !== 0 || !out.includes("Finished")) {
    facts["moonbit_check_warnings"] = unavail("条", "moonbit/（moon check --target all）", how,
      code !== 0 ? "check 失败（类型红）——计数非同口径面不采" : "无 Finished 行——输出截断形态，计数是毒数字");
    return;
  }
  const m = out.match(/Warning \(\w+\)/g);
  const n = m === null ? 0 : m.length;
  // PR #511 审阅 P3-3：Finished 行总数互证——moonc 自报 `(N warnings, E
  // errors)` 是权威总数，与助记计数不等 = 输出形态漂移（防格式变化静默
  // 少计/归零），fail loud 不采。零 warning 形态可能不带 warnings 字段——
  // 此时仅在助记计数 > 0 才判漂移（有 warning 却无总数自报即异常）。
  const fm = /\((\d+) warnings?, \d+ errors?\)/.exec(out);
  if (fm !== null) {
    const reported = Number.parseInt(fm[1]!, 10);
    if (reported !== n) {
      facts["moonbit_check_warnings"] = unavail("条", "moonbit/（moon check --target all）", how,
        `Finished 自报 ${reported} warnings ≠ 助记计数 ${n}——输出形态漂移，须人工核口径`);
      return;
    }
  } else if (n > 0) {
    facts["moonbit_check_warnings"] = unavail("条", "moonbit/（moon check --target all）", how,
      `助记计数 ${n} 但 Finished 行无 warnings 自报——零 warning 形态与漂移不可辨，须人工核`);
    return;
  }
  const f = okFact(n, "条", "moonbit/（moon check --target all，助记形计数 + Finished 互证）", "run", nowISO());
  f.note = "moon check warning 台账键（B3 止涨机制）——增减须归因入台账文档（docs/current/07-质量与裁定/moon-check-warning台账.md）";
  facts["moonbit_check_warnings"] = f;
}

export function collectMoonbitFromOutput(out: string, code: number, facts: Record<string, Fact>): void {
  const m = /Total tests: (\d+), passed: (\d+), failed: (\d+)/.exec(out);
  if (m === null) {
    facts["moonbit_test_passed"] = unavail("用例", "moonbit/（moon test）",
      "cd moonbit && moon test", "未解析到 Total tests 行");
    return;
  }
  const total = Number.parseInt(m[1]!, 10);
  const passed = Number.parseInt(m[2]!, 10);
  const failed = Number.parseInt(m[3]!, 10);
  // PR #457 审阅 P3 处置（2026-11-04，翻案「失败仍记 passed」旧裁）：真值只采
  // 绿运行——偶发一条失败曾把 passed=真值-1 记成 ok 事实，strict 拿它对文档
  // 即 flaky 红（审阅实锤：同命令首采 1186 复采 1187）。失败运行的真值形态 =
  // unavailable（flaky 或真红均须重跑定位），失败量与首败测试名进 note 供诊断。
  if (failed > 0 || code !== 0) {
    const firstFail = out.split("\n").find((l) => l.includes(") failed")) ?? "";
    facts["moonbit_test_passed"] = unavail("用例", "moonbit/（moon test）",
      "cd moonbit && moon test",
      `测试失败非计数漂移：total=${total} passed=${passed} failed=${failed} exit=${code}；首败：${firstFail.trim().slice(0, 140)}`);
    return;
  }
  const f = okFact(passed, "用例", "moonbit/（moon test）", "run", nowISO());
  f.note = `total=${total} failed=${failed} exit=${code}（裸 moon test 口径 = 默认目标后端，不含 native-only 包如 fs/gateway；逐包分解以 moon test -p 为准）`;
  facts["moonbit_test_passed"] = f;
}

// collectMoonbitNativeFromOutput：#308（2026-10-26）——`--target native`
// 全量口径（裸 + native-only 包）的输出解析，与裸口径同构复用判读语义。
export function collectMoonbitNativeFromOutput(out: string, code: number, facts: Record<string, Fact>): void {
  const m = /Total tests: (\d+), passed: (\d+), failed: (\d+)/.exec(out);
  if (m === null) {
    facts["moonbit_test_passed_native"] = unavail("用例", "moonbit/（moon test --target native）",
      "cd moonbit && MOON_CC=clang（Windows 另加 MOONBIT_NEW_NATIVE=0）moon test --target native", "未解析到 Total tests 行");
    return;
  }
  const total = Number.parseInt(m[1]!, 10);
  const passed = Number.parseInt(m[2]!, 10);
  const failed = Number.parseInt(m[3]!, 10);
  // 同裸口径（PR #457 审阅 P3 处置）：失败运行不产真值——见 collectMoonbitFromOutput 注
  if (failed > 0 || code !== 0) {
    const firstFail = out.split("\n").find((l) => l.includes(") failed")) ?? "";
    facts["moonbit_test_passed_native"] = unavail("用例", "moonbit/（moon test --target native）",
      "cd moonbit && MOON_CC=clang（Windows 另加 MOONBIT_NEW_NATIVE=0）moon test --target native",
      `测试失败非计数漂移：total=${total} passed=${passed} failed=${failed} exit=${code}；首败：${firstFail.trim().slice(0, 140)}`);
    return;
  }
  const f = okFact(passed, "用例", "moonbit/（moon test --target native）", "run", nowISO());
  f.note = `total=${total} failed=${failed} exit=${code}（--target native 全量口径 = 裸 moonbit_test_passed + native-only 包〔fs/gateway/cli〕；CI 门禁口径）`;
  facts["moonbit_test_passed_native"] = f;
}

// ─── coverage 记账（#338 批二，2026-10-27）─────────────────────────────────
// 口径锚 = `moon coverage report -f summary` 末行 `Total: covered/total`，
// 键值 = total−covered。**两口径陷阱**：analyze 的 caret 输出末行是
// 「Total: N uncovered line(s) in M file(s)」——展示层另一口径（实测
// 4827 vs 12486 两数并存），正则须 x/y 形态、单数字形态天然不匹配（J9
// 锚 moonbit_fact.test.mts）。覆盖域 = 默认 wasm 轮裸单测（native-only
// 包 gateway/cli 的 157 例不在内）。coverage 仍属实验特性
// （MOON_COVE 双引擎并存），按 #338 拍板只记账不判红。
export function collectMoonbitCoverage(root: string, facts: Record<string, Fact>): void {
  const how = "cd moonbit && moon coverage analyze && moon coverage report -f summary";
  const rA = runCmd(path.join(root, "moonbit"), 15 * 60_000, "moon", "coverage", "analyze");
  if (!rA.ok) {
    facts["moonbit_coverage_uncovered_lines"] = unavail("行", "moonbit/（moon coverage）", how,
      "coverage analyze 超时或 moon 不可用");
    return;
  }
  const rR = runCmd(path.join(root, "moonbit"), 60_000, "moon", "coverage", "report", "-f", "summary");
  if (!rR.ok) {
    facts["moonbit_coverage_uncovered_lines"] = unavail("行", "moonbit/（moon coverage）", how,
      "coverage report 超时或 moon 不可用");
    return;
  }
  collectMoonbitCoverageFromOutput(rR.out, facts);
}

export function collectMoonbitCoverageFromOutput(out: string, facts: Record<string, Fact>): void {
  const ms = [...out.matchAll(/Total:\s*(\d+)\/(\d+)/g)];
  const m = ms[ms.length - 1];
  if (m === undefined) {
    facts["moonbit_coverage_uncovered_lines"] = unavail("行", "moonbit/（moon coverage）",
      "cd moonbit && moon coverage analyze && moon coverage report -f summary",
      "未解析到 Total: covered/total 行");
    return;
  }
  const covered = Number.parseInt(m[1]!, 10);
  const total = Number.parseInt(m[2]!, 10);
  const f = okFact(total - covered, "行", "moonbit/（moon coverage）", "run", nowISO());
  f.note = `covered/total=${covered}/${total}（${(100 * covered / total).toFixed(1)}%）——moon coverage report 末行口径（默认 wasm 轮裸单测域，native-only 包 gateway/cli 不在内）；analyze caret 的「N uncovered」是展示层另一口径不采`;
  facts["moonbit_coverage_uncovered_lines"] = f;
}

// collectMoonbitLexerDiff 采集 S2 词法差分真值（2026-09-19）：
// 四目录稳定语料对拍，值 = 逐字节一致的 TSV 总数（L1+L2 双层）。
// 任一路 FAIL 即 unavailable（不兜底——fail loud 的差分驱动自身就是真值载体）。
function collectMoonbitLexerDiff(root: string, facts: Record<string, Fact>): void {
  // 2026-10-12 采集通道修复：随机生成语料路随 oracle 退役死亡——
  // 真值面改四目录稳定语料（与冻结基线一致=可比语义保留）。
  const how = "node scripts/diff_gate/main.mts lexer <corpus> ×4（四目录冻结基线）";
  let total = 0;
  for (const corpus of ["corpus/baseline", "corpus/knr", "corpus/leetcode", "corpus/gap"]) {
    const r = runCmd(root, 10 * 60_000, "node", "scripts/diff_gate/main.mts", "lexer", corpus);
    if (!r.ok || r.code !== 0) {
      facts["moonbit_lexer_diff_tsv"] = unavail("个", "scripts/diff_gate（lexer 臂）", how,
        `差分失败（${corpus}，exit=${r.code}）：${firstLine(r.out)}`);
      return;
    }
    const p = parseLexerDiffPass(r.out);
    if (!p.ok) {
      facts["moonbit_lexer_diff_tsv"] = unavail("个", "scripts/diff_gate（lexer 臂）", how,
        "未解析到 PASS 行（" + corpus + "）");
      return;
    }
    total += p.n;
  }
  const f = okFact(total, "个", "scripts/diff_gate（lexer 臂）", "run", nowISO());
  f.note = "baseline + K&R + leetcode + gap 全语料 digest 对拍（diff_gate lexer 臂；随机 2400 例通道已随 2026-10-12 digest 化退役——分项随语料目录增删，以 total 为准）";
  facts["moonbit_lexer_diff_tsv"] = f;
}

// parseLexerDiffPass 解析 diff_gate lexer 臂的 PASS 行（J9 埋雷覆盖假输出）。
// 2026-10-25 #307 P2-1 修正：生产者 PASS 行早已 digest 化为「N 个 case hash
// 与冻结基线一致」（diff_gate 五族统一形态）——旧「N 个 TSV」形态不匹配，
// 双跑对拍两版同病 unavailable 掩盖（消费者测试直译 Go 样本未跟上生产者）。
export function parseLexerDiffPass(out: string): { n: number; ok: boolean } {
  const m = /PASS——(\d+) 个 case hash 与冻结基线一致/.exec(out);
  if (m === null) return { n: 0, ok: false };
  return { n: Number.parseInt(m[1]!, 10), ok: true };
}

// collectMoonbitParserDiff 采集 S3 解析差分真值（2026-09-19）：四目录
// 真实语料 E1（AST dump 归一逐字节）+ E2（诊断序列）+ 活性断言 + E3
// （病态 12 样本同等拒绝）+ E4（合法深嵌套反向锚）。任一路 FAIL 即
// unavailable（fail loud）。
function collectMoonbitParserDiff(root: string, facts: Record<string, Fact>): void {
  const how = "node scripts/diff_gate/main.mts parser <corpus> ×4 + --pathological + --legal-deep + --threshold";
  let total = 0;
  for (const corpus of ["corpus/baseline", "corpus/knr", "corpus/leetcode", "corpus/gap"]) {
    // 超时 20min 现为纯慢机余量（canonicalize 抽库后逐样本起进程成本已消除）。
    const r = runCmd(root, 20 * 60_000, "node", "scripts/diff_gate/main.mts", "parser", corpus);
    if (!r.ok || r.code !== 0) {
      facts["moonbit_parser_diff_samples"] = unavail("个", "scripts/diff_gate（parser 臂）", how,
        `E1/E2 差分失败（${corpus}，exit=${r.code}）：${firstLine(r.out)}`);
      return;
    }
    const p = parseParserDiffPass(r.out);
    if (!p.ok) {
      facts["moonbit_parser_diff_samples"] = unavail("个", "scripts/diff_gate（parser 臂）", how,
        "未解析到 PASS 行（" + corpus + "）");
      return;
    }
    total += p.n;
  }
  // E3：病态 12 样本同等拒绝
  let r = runCmd(root, 5 * 60_000, "node", "scripts/diff_gate/main.mts", "parser", "--pathological");
  if (!r.ok || r.code !== 0) {
    facts["moonbit_parser_diff_samples"] = unavail("个", "scripts/diff_gate（parser 臂）", how,
      `E3 病态锚失败（exit=${r.code}）：${firstLine(r.out)}`);
    return;
  }
  // E4：合法深嵌套反向锚
  r = runCmd(root, 5 * 60_000, "node", "scripts/diff_gate/main.mts", "parser", "--legal-deep");
  if (!r.ok || r.code !== 0) {
    facts["moonbit_parser_diff_samples"] = unavail("个", "scripts/diff_gate（parser 臂）", how,
      `E4 反向锚失败（exit=${r.code}）：${firstLine(r.out)}`);
    return;
  }
  // E3+：阈值样本（勘察 §8-E3"新语言重标定后的阈值样本"——S3 审阅
  // 补齐：offsetof 深链 / enum 常量链两侧一致 + 指针多维数组 C 语义）
  r = runCmd(root, 5 * 60_000, "node", "scripts/diff_gate/main.mts", "parser", "--threshold");
  if (!r.ok || r.code !== 0) {
    facts["moonbit_parser_diff_samples"] = unavail("个", "scripts/diff_gate（parser 臂）", how,
      `E3+ 阈值锚失败（exit=${r.code}）：${firstLine(r.out)}`);
    return;
  }
  const f = okFact(total, "个", "scripts/diff_gate（parser 臂）", "run", nowISO());
  f.note = "baseline 366 + K&R 81 + leetcode 138 + gap 16 的 AST dump + 诊断序列归一逐字节一致（含活性 stall=0；分项随语料目录增删，以 total 为准）；E3 病态 12 样本同等拒绝；E4 合法深嵌套两侧成功且 AST 一致；E3+ 阈值样本（offsetof 深链/常量链两侧一致 + 指针多维数组 C 语义折叠）";
  facts["moonbit_parser_diff_samples"] = f;
}

// parseParserDiffPass 解析 parser_diff 的 PASS 行（J9 埋雷覆盖假输出）。
// PASS 行形态沿革：4e86d368 工序③ digest 化（「N 个样本」→「N hash 一致」）
// → diff_gate 五族统一再改为「N 个 case hash 与冻结基线一致（fork 跳过 K）」。
// 2026-10-25 #307 P2-1：对齐现役第三形态（旧两形态均不匹配，防倒退）。
export function parseParserDiffPass(out: string): { n: number; ok: boolean } {
  const m = /PASS——(\d+) 个 case hash 与冻结基线一致/.exec(out);
  if (m === null) return { n: 0, ok: false };
  return { n: Number.parseInt(m[1]!, 10), ok: true };
}

// firstLine 取输出首行（诊断信息裁剪用）。
function firstLine(s: string): string {
  const i = s.indexOf("\n");
  return i >= 0 ? s.slice(0, i) : s;
}

// ─── 主入口 ─────────────────────────────────────────────────────────────────

// runKeys 是需要实际执行才能取得真值的事实；未执行时沿用上次采集值（标 cached），
// 这样 `--run` 补全一次之后，日常运行不必每次重跑防线。
export const RUN_KEYS = [
  "replay_assertions", "serve_smoke_assertions",
  "cargo_test_passed", "cargo_test_suites",
  "moonbit_test_passed", "moonbit_lexer_diff_tsv",
  "moonbit_parser_diff_samples",
  "moonbit_test_passed_native",
  "moonbit_coverage_uncovered_lines",
  "moonbit_check_warnings",
  // #534 门面数字键（opcode_variants / diag_code_count）**不入本表**：它们是
  // 静态采集（源码扫描，毫秒级），源就在仓内——采集失败=代码或数据缺陷，
  // 必须落到「待采集」让 --strict 判红。入表曾让采集器坏掉时走「沿用上次
  // 采集」静默绿（#541 审阅 P2-1 实测：正则失效后 `--run --strict` 仍
  // EXIT=0，只剩一行软提示）。J9 锚 facts_keys.test.mts「静态键不沿用」。
];

// markRetiredFacts：Rust 退役键统一 unavailable（工序④删区批 2026-10-05）。
// 2026-10-25 #307 P2-2：replay_assertions / serve_smoke_assertions 移出本表——
// 两采集器现役（node .mts 形态，--run 真跑），此前被本表无条件覆盖回
// unavailable「真值源退役」= 白跑 + 丢弃（退役的只是 Rust 臂，非整键）。
export function markRetiredFacts(facts: Record<string, Fact>): void {
  const how = "Rust oracle 已于工序④删区退役（2026-10-05）——历史值见 tag rust-oracle-freeze 与 0.8.0 发布档案";
  for (const k of [
    "shadow_c_cases", "shadow_c_match", "shadow_c_known_issue",
    "shadow_c_gap_extension", "shadow_c_gaps",
    "cargo_test_passed", "cargo_test_suites",
  ]) {
    facts[k] = unavail("用例", "native/（已删除）", how, "真值源退役");
  }
}

export function collectAll(
  root: string,
  run: boolean,
  runSlow: boolean,
  cargoLog: string,
  prev: FactsDoc | null,
): FactsDoc {
  const facts: Record<string, Fact> = {};
  collectFailureLedgers(root, facts);
  collectCaseDirs(root, facts);
  collectRehostDispatch(root, facts);
  collectOpcodeVariants(root, facts);
  collectDiagCodeCount(root, facts);
  collectTeachingCardCount(root, facts);
  collectAbiVersion(root, facts);
  collectMoonbitPackages(root, facts);

  if (run) {
    collectReplay(root, facts);
    collectServeSmoke(root, facts);
    collectMoonbit(root, facts);
    collectMoonbitLexerDiff(root, facts);
    collectMoonbitParserDiff(root, facts);
    // B3 台账机制（2026-11-13）：warning 计数与测试计数同采集档（--run）
    collectMoonbitCheckWarnings(root, facts);
  } else {
    facts["replay_assertions"] = unavail("条", "scripts/replay/replay_s1_s5.mts", "--run",
      "需 --run 才执行");
    facts["serve_smoke_assertions"] = unavail("项", "scripts/serve_smoke", "--run",
      "需 --run 才执行");
    facts["moonbit_test_passed"] = unavail("用例", "moonbit/（moon test）", "--run",
      "需 --run 才执行");
    // #308：native 口径键占位必须与裸键对称——沿用逻辑只接「新采
    // unavailable + 旧值 ok」形态，缺失（键不存在）= 沿用被跳过 ⇒ 落盘
    // 丢键 ⇒ 文档引用进「待采集」假绿面（#298 病族第三例，J9 锚
    // moonbit_fact.test.mts「collectAll 非 --run 对称占位」）。
    facts["moonbit_test_passed_native"] = unavail("用例", "moonbit/（moon test --target native）", "--run",
      "需 --run 才执行");
    facts["moonbit_lexer_diff_tsv"] = unavail("个", "scripts/diff_gate（lexer 臂）", "--run",
      "需 --run 才执行");
    facts["moonbit_parser_diff_samples"] = unavail("个", "scripts/diff_gate（parser 臂）", "--run",
      "需 --run 才执行");
    // B3：占位与 RUN_KEYS 对称（#298 病族——缺占位=沿用跳过=落盘丢键假绿）
    facts["moonbit_check_warnings"] = unavail("条", "moonbit/（moon check --target all）", "--run",
      "需 --run 才执行");
    // #534：静态键的占位只在采集器整体未产出时兜底（正常路径上方静态区
    // 已写值，不得覆盖）——键缺失=落盘丢键假绿（#298 病族）防线对称。
    if (!("opcode_variants" in facts)) {
      facts["opcode_variants"] = unavail("条", "moonbit/opcode/opcode.mbt", "确认枚举块形态", "静态采集未产出（键缺失防线）");
    }
    if (!("diag_code_count" in facts)) {
      facts["diag_code_count"] = unavail("个", "scripts/moonbit/diagnostics_data/error_codes.json", "确认数据文件存在", "静态采集未产出（键缺失防线）");
    }
    if (!("teaching_card_count" in facts)) {
      facts["teaching_card_count"] = unavail("条", "scripts/moonbit/diagnostics_data/catalog.json", "确认数据文件存在", "静态采集未产出（键缺失防线）");
    }
  }
  if (cargoLog !== "") {
    // CI 接线路径：日志由 cargo test 步骤 tee 落盘，此处只解析不重跑。
    collectCargoTestFromLog(root, cargoLog, facts);
  } else if (runSlow) {
    collectCargoTest(root, facts);
  } else {
    facts["cargo_test_passed"] = unavail("用例", "cargo test", "--run-slow 或 --cargo-log",
      "需 --run-slow 才执行（很慢）；CI 传 --cargo-log 解析已落盘日志");
    // suites 必须与 passed 对称地占位 unavailable（2026-09-22 实测踩坑，
    // J9 锚 cargo_fact_test）。
    facts["cargo_test_suites"] = unavail("个", "cargo test", "--run-slow 或 --cargo-log",
      "需 --run-slow 才执行（很慢）；CI 传 --cargo-log 解析已落盘日志");
  }

  // coverage 记账键（#338 批二，2026-10-27）：--run-slow 档采集——冷
  // instrumentation 全量重编分钟级，不进 CI --run 关键路径（nightly
  // coverage-sentinel job 消费）。只记账不判红：无 docs 声明引用，
  // --strict 的待采集红仅对有消费点的键生效（#298 判定器语义）。
  if (runSlow) {
    collectMoonbitCoverage(root, facts);
  } else {
    facts["moonbit_coverage_uncovered_lines"] = unavail("行", "moonbit/（moon coverage）", "--run-slow",
      "需 --run-slow 才执行（覆盖率 instrumentation 很慢）");
  }

  // 沿用上次采集（仅当本轮没拿到真值）
  if (prev !== null) {
    for (const k of RUN_KEYS) {
      const f = facts[k];
      if (f === undefined || f.status !== "unavailable") continue;
      const pv = prev.facts[k];
      if (pv === undefined || pv.value === null || pv.value === undefined) continue;
      const carried: Fact = { ...pv, svalue: pv.svalue };
      carried.status = "cached";
      carried.note = `沿用上次采集（as_of=${pv.as_of}）；重跑请加 --run`;
      facts[k] = carried;
    }
  }

  // Go 版 defer markRetiredFacts(facts) 直译：返回前最终覆盖退役键
  // （历史值锚 git 历史 + 0.8.0 档案；prev 沿用结果同被覆盖——退役键
  // 的真值源永久消失，缓存无意义）。
  markRetiredFacts(facts);

  return { schema: FACTS_SCHEMA, generated_at: nowISO(), git: gitInfo(root), facts };
}

// cachedKeys 返回本轮沿用上次采集的事实键。
export function cachedKeys(doc: FactsDoc): string[] {
  const out: string[] = [];
  for (const k of Object.keys(doc.facts)) {
    if (doc.facts[k]!.status === "cached") out.push(k);
  }
  return byteSort(out);
}

// demoteStale 真值新鲜度门禁：as_of 距今超过预算的真值降级为待采集
// （value 置 null、status=stale）——不参与漂移判定与 sync，防止用陈旧
// 真值判新文档、把错数字写进文档。返回降级条数。
// as_of 两种格式都兼容：RFC3339（mtimeISO / run 采集）与退役 shadow 产物
// 的 "2006-01-02 15:04:05"（本地时间，无时区）。解析失败的保守不降级
// （缺年龄信息时不动真值，与"不猜"原则一致）。
export function demoteStale(doc: FactsDoc, maxAgeMs: number): number {
  if (maxAgeMs <= 0) return 0;
  const now = new Date();
  let n = 0;
  for (const k of Object.keys(doc.facts)) {
    const v = doc.facts[k]!;
    if (v.value === null || v.as_of === "") continue;
    const t = parseAsOf(v.as_of);
    if (t === null) continue;
    // 超龄只对"须重跑才保真"的 provenance 生效：read_const /
    // parse_markdown / count_dir 的 as_of 是**源文件 mtime**——源未变
    // 即真值有效，按采集动作超龄判会永久假红（2026-09-21 实证）。
    if (v.provenance === "read_const" || v.provenance === "parse_markdown" || v.provenance === "count_dir") {
      continue;
    }
    if (now.getTime() - t.getTime() > maxAgeMs) {
      n++;
      v.status = "stale";
      v.note = `真值超龄（as_of=${v.as_of}，预算 ${goDurationString(maxAgeMs)}）——已降级待采集，勿用于判定`;
      v.value = null;
      v.how_to_get = "加 --run（或 --run-slow）刷新采集";
    }
  }
  return n;
}

function parseAsOf(s: string): Date | null {
  const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:?\d{2})$/.exec(s);
  if (m !== null) {
    const [, y, mo, d, h, mi, sec, frac, tz] = m;
    let ms = Date.UTC(
      Number(y), Number(mo) - 1, Number(d),
      Number(h), Number(mi), Number(sec), frac !== undefined ? Number((frac + "00").slice(0, 3)) : 0,
    );
    if (tz !== undefined && tz !== "Z") {
      const sign = tz.startsWith("-") ? -1 : 1;
      const digits = tz.slice(1).replace(":", "");
      const off = Number(digits.slice(0, 2)) * 60 + Number(digits.slice(2));
      ms -= sign * off * 60_000;
    }
    return new Date(ms);
  }
  // "2006-01-02 15:04:05"（本地时区，无时区尾注——Go ParseInLocation(time.Local)）
  const m2 = /^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})$/.exec(s);
  if (m2 !== null) {
    const [, y, mo, d, h, mi, sec] = m2;
    return new Date(Number(y), Number(mo) - 1, Number(d), Number(h), Number(mi), Number(sec));
  }
  return null;
}

// writeFacts 序列化口径（对拍关键）：Go json.MarshalIndent(doc, "", "  ") 直译——
// 顶层声明序 schema/generated_at/git/facts；git 内 rev/branch/dirty；Fact 内
// value/svalue(omitempty)/unit/source/provenance/as_of/status/note/how_to_get；
// facts map 键按字节字典序；<>& 与 U+2028/9 转义（SetEscapeHTML）；尾换行。
export function writeFacts(doc: FactsDoc, out: string): void {
  fs.mkdirSync(path.dirname(out), { recursive: true });
  const factsObj: Record<string, unknown> = {};
  for (const k of byteSort(Object.keys(doc.facts))) {
    const f = doc.facts[k]!;
    const item: Record<string, unknown> = { value: f.value };
    if (f.svalue !== undefined && f.svalue !== "") item.svalue = f.svalue;
    item.unit = f.unit;
    item.source = f.source;
    item.provenance = f.provenance;
    item.as_of = f.as_of;
    item.status = f.status;
    item.note = f.note;
    item.how_to_get = f.how_to_get;
    factsObj[k] = item;
  }
  const ordered = {
    schema: doc.schema,
    generated_at: doc.generated_at,
    git: { rev: doc.git.rev, branch: doc.git.branch, dirty: doc.git.dirty },
    facts: factsObj,
  };
  fs.writeFileSync(out, goJSONMarshalIndent(ordered) + "\n", { mode: 0o644 });
}

// fmtWidth 复刻 Go fmt %-Ns 的宽度（按 Unicode 码点计——fmt 对字符串宽度
// 按 rune 计；BMP 内中文 rune 数 = UTF-16 code unit 数，padEnd 等价）。
export function fmtWidth(s: string, n: number): string {
  const w = [...s].length;
  return w >= n ? s : s + " ".repeat(n - w);
}

// fmtStart 复刻 Go fmt %Ns（右对齐）。
export function fmtStart(s: string, n: number): string {
  const w = [...s].length;
  return w >= n ? s : " ".repeat(n - w) + s;
}

export function printFacts(doc: FactsDoc): void {
  const g = doc.git;
  const dirty = g.dirty ? " (dirty)" : "";
  console.log(`\n事实台账 — ${doc.generated_at}  git=${g.rev}${dirty}`);
  console.log("-".repeat(78));
  const keys = byteSort(Object.keys(doc.facts));
  console.log(fmtWidth("事实键", 26) + fmtStart("值", 10) + "  " + fmtWidth("状态", 12) + "来源");
  console.log("-".repeat(78));
  let unavailN = 0;
  for (const k of keys) {
    const v = doc.facts[k]!;
    let val = "—";
    if (v.value !== null && v.value !== undefined) val = String(v.value);
    if (v.status === "unavailable") unavailN++;
    console.log(fmtWidth(k, 26) + fmtStart(val, 10) + "  " + fmtWidth(v.status, 12) + v.source);
  }
  console.log("-".repeat(78));
  console.log(`共 ${keys.length} 项，其中 ${unavailN} 项不可得（不兜底，见 how_to_get）\n`);
}
