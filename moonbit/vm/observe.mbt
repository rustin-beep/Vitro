///| L7 执行层·VM 域：**教学观测面**（S8 批一号三段-a，2026-10-01）——
/// 历史蓝本 Rust `crates/vitro_vm/src/core/{state,memory}.rs` 的观测方法族
/// （tag rust-oracle-freeze 可回溯，2026-10-05 删区；现为本仓自主基线：
/// get_current_line/get_call_stack/take_vis_events/get_variable_snapshot/
/// find_variable_name_at_addr/get_array_snapshots）——time_travel collector
/// （批一号三段-b）的 VM 调用面，StepPayload 十四字段的引擎侧数据源。
///
/// **与历史蓝本的实现差登记（2026-10-01）**：
/// - 蓝本观测裸读 `self.memory[...]`（前置地址检查后直接索引）；MoonBit
///   载体 `bytes` priv（memory 包白箱纪律），本侧走受检 `load_*`——Err
///   （freed 堆窗口等）防御跳过该符号。活作用域变量的地址经前置过滤
///   （NULL 区/上界）后 Err 概率≈0；Rust 裸读 freed 区展示陈旧值的形态
///   在此路径不可达（残值展示走 pointer_snapshots，批三段-b）。
/// - `get_call_stack` 不暴露整表句柄（MoonBit struct 引用语义——陷阱
///   #30：返回内部 Array = 暴露可写句柄），改 `call_stack_len` +
///   `call_stack_at` 索引读口；Rust `&[CallFrame]` 借用天然只读，本侧
///   以窄口等价。
///
/// 依赖件登记：type_display_name/base_element_type 上提 ast（本批触发，
/// gateway 私有 → ast pub）；format_fixed pub 化（host，{:.2} 语义单源）。

///|
/// 变量快照（Rust vitro_runtime::VariableSnapshotData 照搬）——ty 保持
/// ast 形态（文本化在消费方 collector：L9 可 import ast+protocol）。
#derive(Debug)
pub(all) struct VariableSnapshotData {
  name : String
  addr : UInt32
  is_local : Bool
  ty : @ast.Type
  /// 位模式值（Rust `u64 as i64`：Double 按位重解释，其余按 i32 符号扩展）。
  value : Int64
}

///|
pub extend VariableSnapshotData with Debug::{to_repr}

///|
/// 数组元素快照（Rust vitro_runtime::ArraySnapshotData 照搬）。
pub(all) struct ArraySnapshotData {
  name : String
  /// 元素类型显示名（type_display_name(base_element_type(ty))——与
  /// local_vars 的 ty 渲染同一来源，防两处手写映射漂移）。
  element_ty : String
  /// 元素值文本（Char 可打印 `'c'` 形态 / 数值 to_string / Float·Double
  /// 定点两位 {:.2}——host format_fixed half-even 同语义）。
  elements : Array[String]
  /// U2#10：超出 256 截断标记（payload 级可见，消费方不得当全量）。
  truncated : Bool
  /// 数组维度表（外→内，如 `int m[2][3]` = [2, 3]；一维 = [N]）。
  /// 2026-11-14 批 B（#517 P2-08）：`elements` 是扁平元素，维度信息此前
  /// 在观测面即丢失（`base_element_type` 把 `int m[2][3]` 剥成 int），
  /// 宿主只能画成一维 6 格。`dims` 由 `Type::dims()` 直读，零推算。
  dims : Array[Int32]
}

///|
/// 数组快照元素上限（Rust MAX_ARRAY_SNAPSHOT_ELEMENTS = 256——`int
/// a[50000]` × 2000 帧窗口 5~20GB 形态的截断锚，协议字段级标记）。
const MAX_ARRAY_SNAPSHOT_ELEMENTS : Int32 = 256

///|
/// 当前执行行（state.rs:566 照搬——读口）。
pub fn VitroVM::get_current_line(self : VitroVM) -> Int32 {
  self.current_line
}

///|
/// 调用栈深度（观测窄口之一）。
pub fn VitroVM::call_stack_len(self : VitroVM) -> Int32 {
  self.call_stack.length()
}

///|
/// 调用栈按层读（观测窄口之二——0 = 最外层，len-1 = 当前帧）。
pub fn VitroVM::call_stack_at(self : VitroVM, idx : Int32) -> CallFrame {
  self.call_stack[idx]
}

///|
/// 取走队列中累积的可视化事件（state.rs:352 std::mem::take 同义——取出
/// 即清空，消费方幂等）。
pub fn VitroVM::take_vis_events(self : VitroVM) -> Array[VisEventData] {
  let out = self.vis_event_queue
  self.vis_event_queue = []
  out
}

///|
/// 当前帧可见变量的快照（memory.rs:268-336 照搬）。
///
/// 作用域过滤与择优规则（逐条照搬）：
/// - 函数归属：局部符号 func_name ≠ 当前函数 → 跳过（全局符号恒入）；
/// - 无有效执行位置（预热步 current_line ≤ 0）：**保守不输出局部变量**
/// （同名变量退化为"取声明最晚者"会误导消费方）；
/// - 声明行晚于当前行（decl_line > current_line）→ 未进作用域，跳过；
/// - 局部地址 = 帧 locals_base + sym.addr；全局 = GLOBAL_START + addr；
/// - 越界（vaddr+4/8 > MEM_SIZE 或 < NULL_TRAP_SIZE）跳过；
/// - 同名择优：**声明行更晚者胜**（shadow 规则），等行后者覆盖。
pub fn VitroVM::get_variable_snapshot(
  self : VitroVM,
) -> Array[VariableSnapshotData] {
  let frame : CallFrame? = if self.call_stack.length() > 0 {
    Some(self.call_stack[self.call_stack.length() - 1])
  } else {
    None
  }
  let current_func = match frame {
    Some(f) => f.func_name
    None => ""
  }
  let current_line = self.get_current_line()
  let result : Array[VariableSnapshotData] = []
  // 名字 → (已选条目声明行, result 下标)
  let chosen : Map[String, (Int32, Int32)] = Map([])
  for sym in self.symbols {
    if sym.func_name != "" && sym.func_name != current_func {
      continue
    }
    if sym.is_local && current_line <= 0 {
      continue
    }
    if sym.decl_line > 0 && current_line > 0 && sym.decl_line > current_line {
      continue
    }
    let vaddr : UInt32 = if sym.is_local {
      match frame {
        Some(f) => f.locals_base + sym.addr
        None => continue
      }
    } else {
      @bytecode.GLOBAL_START + sym.addr
    }
    if vaddr + 4U > @bytecode.MEM_SIZE || vaddr < @bytecode.NULL_TRAP_SIZE {
      continue
    }
    // Double 宽读（8 字节）；其余 4 字节 i32 符号扩展（Rust `as i64`）
    let val : Int64 = if sym.ty.kind() is TK_Double {
      if vaddr + 8U > @bytecode.MEM_SIZE {
        continue
      }
      match self.memory.load_u64(self.mem_map, vaddr) {
        Ok(bits) => bits.reinterpret_as_int64()
        Err(_) => continue // 受检读防御跳过（见模块头注实现差登记）
      }
    } else {
      match self.memory.load_u32(self.mem_map, vaddr) {
        Ok(bits) => bits.reinterpret_as_int().to_int64()
        Err(_) => continue
      }
    }
    let snap : VariableSnapshotData = {
      name: sym.name,
      addr: vaddr,
      is_local: sym.is_local,
      ty: sym.ty,
      value: val,
    }
    match chosen.get(sym.name) {
      Some((prev_line, idx)) =>
        if sym.decl_line >= prev_line {
          result[idx] = snap
          chosen.set(sym.name, (sym.decl_line, idx))
        }
      None => {
        chosen.set(sym.name, (sym.decl_line, result.length()))
        result.push(snap)
      }
    }
  }
  result
}

///|
/// 跨帧解析：addr 归属的变量名（memory.rs:351-379 照搬——指针快照
/// target_name 源：`swap(int*, int*)` 体内取调用者 `x` 的名字，当前帧
/// 符号表里没有，需扩到全局 + 全部活跃帧，由内向外"最近定义优先"）。
///
/// 可见性判定与 get_variable_snapshot 同源；命中 = 地址等于变量起始，
/// 或落在数组的元素区间内（&arr[2] 归属 arr——slot_covers）；其他复合
/// 类型无布局信息只精确匹配（schema §2.5 已知限制）。
pub fn VitroVM::find_variable_name_at_addr(
  self : VitroVM,
  addr : UInt32,
) -> String? {
  // 全局先行（Rust 同序）
  for sym in self.symbols {
    if sym.is_local {
      continue
    }
    if slot_covers(self, sym, @bytecode.GLOBAL_START + sym.addr, addr) {
      return Some(sym.name)
    }
  }
  // 活跃帧由内向外
  let n = self.call_stack.length()
  let mut idx = n - 1
  while idx >= 0 {
    let frame = self.call_stack[idx]
    // 帧的"当前执行行"：顶层帧取 current_line，其余取被调帧记录的
    // caller_line（call_stack[i+1].caller_line 正是帧 i 的当前行）
    let frame_line = if idx + 1 < n {
      self.call_stack[idx + 1].caller_line
    } else {
      self.current_line
    }
    for sym in self.symbols {
      if !sym.is_local || sym.func_name != frame.func_name {
        continue
      }
      if sym.decl_line > 0 && frame_line > 0 && sym.decl_line > frame_line {
        continue
      }
      if slot_covers(self, sym, frame.locals_base + sym.addr, addr) {
        return Some(sym.name)
      }
    }
    idx = idx - 1
  }
  None
}

///|
/// 变量槽 base 是否覆盖 addr（memory.rs:479-497 slot_covers 照搬）：
/// 精确命中恒真；数组类型额外接受元素区间（开区间 base < addr <
/// base + count×elem_size）；元素宽度按 `base_kind` 判定（审阅 P1 修复
/// 2026-10-01：原误用 `sym.ty.kind()`——数组自身恒落默认臂 4，double/char
/// 数组区间归属双向出错；oracle memory.rs:490 用 `base_kind`，与
/// get_array_snapshots 取值口径同源——char 1 / double·long long 8 / 其余 4）。
fn slot_covers(
  vm : VitroVM,
  sym : @bytecode.Symbol,
  base : UInt32,
  addr : UInt32,
) -> Bool {
  if base == addr {
    return true
  }
  if !(sym.ty.kind() is TK_Array) {
    return false
  }
  let count = sym.ty.array_size()
  if count <= 0 {
    return false
  }
  // 病 81：struct/union 数组按真实布局步长（原兜底 4——struct 数组
  // 尾部地址变量归属判定失败/误归属）
  let elem_size : UInt32 = vm.elem_size_of_kind(sym.ty)
  addr > base && addr < base + count.reinterpret_as_uint() * elem_size
}

///|
/// 全部数组变量的元素快照（memory.rs:379-463 照搬——算法可视化条形图
/// 数据源）。逐元素文本化（Char 可打印形态 / Int·LongLong 位模式 /
/// Float·Double 定点两位 {:.2}）；256 截断置 truncated。
pub fn VitroVM::get_array_snapshots(self : VitroVM) -> Array[ArraySnapshotData] {
  let result : Array[ArraySnapshotData] = []
  let frame : CallFrame? = if self.call_stack.length() > 0 {
    Some(self.call_stack[self.call_stack.length() - 1])
  } else {
    None
  }
  // #517 P1-3（2026-11-14，B2/A1-A4）：作用域过滤与 get_variable_snapshot
  // 同源——修前无函数归属过滤，被调函数帧把 main 的数组符号按**当前帧**
  // locals_base 连读：舞台首格=形参指针值（1048560 实录）、后续格=被调
  // 局部变量冒充（quick_sort 帧 a = [ptr, lo, hi, pivot]）。数组形参的
  // 本体在调用方帧/全局——长度经指针解引用视图（下方第二段）恢复，
  // 全局数组恒入（A2 实测全局 tmp 在被调帧数据真实）。
  let current_func : String = match frame {
    Some(f) => f.func_name
    None => ""
  }
  let current_line = self.get_current_line()
  for sym in self.symbols {
    if !(sym.ty.kind() is TK_Array) {
      continue
    }
    if sym.func_name != "" && sym.func_name != current_func {
      continue
    }
    if sym.is_local && current_line <= 0 {
      continue
    }
    if sym.decl_line > 0 && current_line > 0 && sym.decl_line > current_line {
      continue
    }
    let vaddr : UInt32 = if sym.is_local {
      match frame {
        Some(f) => f.locals_base + sym.addr
        None => continue
      }
    } else {
      @bytecode.GLOBAL_START + sym.addr
    }
    let array_size = sym.ty.array_size()
    if array_size <= 0 {
      continue
    }
    let (elements, truncated) = self.snapshot_elements(
      vaddr,
      array_size,
      sym.ty,
    )
    result.push({
      name: sym.name,
      element_ty: @ast.type_display_name(@ast.base_element_type(sym.ty)),
      elements,
      truncated,
      dims: sym.ty.dims().copy(),
    })
  }
  // #517 P1-3 后半：数组形参解引用视图——`void f(int a[], n)` 的形参符号
  // ty=int*（decay），指针值指向实参数组真身；被调帧舞台显示**实参内容**
  // （主冒烟锚 bubble_sort 帧的 arr 即此形态——纯过滤会把排序动画舞台清
  // 空）。长度来源 = 全局/活跃帧中地址覆盖 target 的数组符号（slot_covers
  // 单源，由内向外）；找不到覆盖符号（malloc 堆数组/悬垂）不产快照——
  // 诚实空态；双指针（int**）只解一层不产。
  if current_line > 0 {
    for sym in self.symbols {
      if !(sym.ty.kind() is TK_Pointer) {
        continue
      }
      if !sym.is_local || sym.func_name != current_func {
        continue
      }
      if sym.decl_line > 0 && sym.decl_line > current_line {
        continue
      }
      guard frame is Some(f) else { continue }
      // 双指针不解（base 指针 = 元素也是指针——快照无元素语义）
      if sym.ty.base_kind() is TK_Pointer {
        continue
      }
      let slot = f.locals_base + sym.addr
      if slot + 4U > @bytecode.MEM_SIZE || slot < @bytecode.NULL_TRAP_SIZE {
        continue
      }
      let target = match self.memory.load_u32(self.mem_map, slot) {
        Ok(t) => t
        Err(_) => continue
      }
      if target < @bytecode.NULL_TRAP_SIZE || target + 4U > @bytecode.MEM_SIZE {
        continue
      }
      match self.find_covering_array(target) {
        None => ()
        Some(count) => {
          if count <= 0 {
            continue
          }
          let pointee : @ast.Type = match sym.ty {
            Pointer(p, _) => p
            _ => sym.ty
          }
          let (elements, truncated) = self.snapshot_elements(
            target, count, pointee,
          )
          // #519 合入的解引用视图构造点：dims 由 pointee（数组）直读；
          // 标量 pointee 的覆盖数组按一维 [count] 呈现（多维也确无维度可读）。
          let dims : Array[Int32] = match pointee {
            Array(_, _, ds, _, _, _) => ds.copy()
            _ => [count]
          }
          result.push({
            name: sym.name,
            element_ty: @ast.type_display_name(@ast.base_element_type(pointee)),
            elements,
            truncated,
            dims,
          })
        }
      }
    }
  }
  result
}

///|
/// 元素批量读取（主循环与形参解引用视图共用单源）：按 base_kind 宽度逐
/// 元素文本化（Char 可打印形态 / Int·LongLong 位模式 / Float·Double 定点
/// 两位）；256 截断置 truncated；读失败（freed 堆等）中断——防御跳过。
fn VitroVM::snapshot_elements(
  self : VitroVM,
  vaddr : UInt32,
  count : Int32,
  ty : @ast.Type,
) -> (Array[String], Bool) {
  // 审阅 P2 修复（2026-10-01）：宽度与取值按 `base_kind`（先解一层指针、
  // 数组递归剥层——oracle memory.rs:398 同源）；病 81：struct/union 元素
  // 按真实布局步长（原兜底 4）
  let elem_size : UInt32 = self.elem_size_of_kind(ty)
  let bk = ty.base_kind()
  // U2#10：声明长度超 256 → 截断 + 标记
  let truncated = count > MAX_ARRAY_SNAPSHOT_ELEMENTS
  let take_elems = if count > MAX_ARRAY_SNAPSHOT_ELEMENTS {
    MAX_ARRAY_SNAPSHOT_ELEMENTS
  } else {
    count
  }
  let elements : Array[String] = []
  for i = 0; i < take_elems; i = i + 1 {
    let addr = vaddr + i.reinterpret_as_uint() * elem_size
    // NULL 区检查；上界在后续读的 Err 防御兜底（Rust break 同位）
    if addr < @bytecode.NULL_TRAP_SIZE {
      break
    }
    match bk {
      TK_Char => {
        let b = match self.memory.load_i8(self.mem_map, addr) {
          Ok(v) => v
          Err(_) => break
        }
        if b >= 32 && b <= 126 {
          // 可打印：'c' 形态（b 已是码点；unsafe_to_char——域内已判）
          elements.push("'\{b.unsafe_to_char()}'")
        } else {
          elements.push("\{b}")
        }
      }
      TK_Int => {
        let v = match self.memory.load_u32(self.mem_map, addr) {
          Ok(bits) => bits.reinterpret_as_int()
          Err(_) => break
        }
        elements.push("\{v}")
      }
      TK_Float => {
        let v = match self.memory.load_u32(self.mem_map, addr) {
          Ok(bits) => Float::reinterpret_from_uint(bits)
          Err(_) => break
        }
        elements.push(@host.format_fixed(v.to_double(), 2))
      }
      TK_Double => {
        let v = match self.memory.load_u64(self.mem_map, addr) {
          Ok(bits) => bits.reinterpret_as_double()
          Err(_) => break
        }
        elements.push(@host.format_fixed(v, 2))
      }
      TK_LongLong => {
        let v = match self.memory.load_u64(self.mem_map, addr) {
          Ok(bits) => bits.reinterpret_as_int64()
          Err(_) => break
        }
        elements.push("\{v}")
      }
      _ => elements.push("?")
    }
  }
  (elements, truncated)
}

///|
/// 地址覆盖归属的数组长度查找（#517 P1-3 形参解引用视图的长度源）：
/// 全局先行、活跃帧由内向外（find_variable_name_at_addr 同序）。
/// PR #519 审阅 P2-1 勘正：要求**首地址精确命中**——`int *p = &a[1];`
/// 指向数组内部的指针按「区间覆盖」取整数组长度会读到尾后栈垃圾
/// （p=[20,30,40,1048544] 实锤）；非首命中不产快照（漏报方向安全——
/// 指向内部的展示走 pointer_snapshots 面）。
fn VitroVM::find_covering_array(self : VitroVM, target : UInt32) -> Int32? {
  for sym in self.symbols {
    if !sym.is_local && sym.ty.kind() is TK_Array {
      if @bytecode.GLOBAL_START + sym.addr == target {
        return Some(sym.ty.array_size())
      }
    }
  }
  let n = self.call_stack.length()
  let mut idx = n - 1
  while idx >= 0 {
    let f = self.call_stack[idx]
    for sym in self.symbols {
      if sym.is_local &&
        sym.ty.kind() is TK_Array &&
        sym.func_name == f.func_name {
        if f.locals_base + sym.addr == target {
          return Some(sym.ty.array_size())
        }
      }
    }
    idx = idx - 1
  }
  None
}

///|
/// 最近访问变量条数（观测窄口——last_accessed_vars 每步重置、不随快照）。
pub fn VitroVM::accessed_len(self : VitroVM) -> Int32 {
  self.last_accessed_vars.length()
}

///|
/// 最近访问变量按序读（Rust get_last_accessed_vars → collector 消费面）。
pub fn VitroVM::accessed_at(self : VitroVM, idx : Int32) -> VariableAccess {
  self.last_accessed_vars[idx]
}

///|
/// 执行热力图读口（窄口——`heatmap` 是可变定长数组〔P0b-1〕，字段直读会
/// 泄漏可写句柄，call_stack_at 同款纪律）。行未命中（未记/未扩容/负值）
/// 返回 0（Rust `unwrap_or(0)` 同口径；原 Map None→0 等价）。
pub fn VitroVM::heatmap_count_at(self : VitroVM, line : Int32) -> UInt64 {
  if line >= 0 && line < self.heatmap.length() {
    self.heatmap[line]
  } else {
    0UL
  }
}

///|
/// 清空断点集合（Rust vm.clear_breakpoints——serve breakpoints.set 先清后设）。
pub fn VitroVM::clear_breakpoints(self : VitroVM) -> Unit {
  self.breakpoints.clear()
}

///|
/// 加断点行号（Rust vm.add_breakpoint；非正行号由调用方过滤——serve 层口径）。
pub fn VitroVM::add_breakpoint(self : VitroVM, line : Int32) -> Unit {
  self.breakpoints.insert(line)
}

///|
/// 生效断点行号（升序读回——breakpoints.set 回显的真源；病 7 修复配套，
/// #47 2026-10-09：回显须与实际生效集一致——过滤/去重后的 Set 视图，
/// 而非请求原始数组）。
pub fn VitroVM::breakpoints_sorted(self : VitroVM) -> Array[Int32] {
  let arr : Array[Int32] = []
  for l in self.breakpoints {
    arr.push(l)
  }
  arr.sort()
  arr
}

///|
/// 恢复推进（Rust vm.resume——清空断点即恢复的 serve 出口语义；命名同
/// engine 侧 unpause 先例避免保留字）。
pub fn VitroVM::unpause(self : VitroVM) -> Unit {
  self.paused = false
}

///|
/// 病 81 修（#71，2026-10-16）+ 勘误（2026-10-17 审阅 P1-①）：vm 侧
/// 元素步长——base_kind 表对 Struct/Union 不再落兜底 4，按真实布局算
/// （struct=Σ字段 / union=max，@ast.compute_type_size 与 codegen/typeck
/// 同源语义）。**尺寸输入 = 基元素类型**：调用方传的是数组类型，整型
/// 直入 compute_type_size 会走其 Array 臂（total_elements × 基元素）得
/// **数组总长**，步长被放大 count 倍（struct P[3] 得 24 应 8）；定义
/// 缺失退 4 = 装载缺口防御（compute_type_size 缺定义得 0，会令区间
/// 塌缩，须显式护住）。其余 kind 维持 base_kind 表（char*[2] 解一层
/// 指针按 1——oracle memory.rs 观测层冻结口径，锚六在案）。
fn VitroVM::elem_size_of_kind(self : VitroVM, ty : @ast.Type) -> UInt32 {
  match ty.base_kind() {
    TK_Char => 1U
    TK_Double | TK_LongLong => 8U
    TK_Struct | TK_Union => {
      let elem = ty.base_element_type()
      let defs = if ty.base_kind() is TK_Struct {
        self.struct_defs
      } else {
        self.union_defs
      }
      match defs.get(elem.name()) {
        Some(_) =>
          @ast.compute_type_size(
            elem,
            self.struct_defs,
            self.union_defs,
            Map([]),
          ).reinterpret_as_uint()
        None => 4U
      }
    }
    _ => 4U
  }
}
