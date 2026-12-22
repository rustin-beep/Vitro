// 蓝本注记：文内 Rust 源引用（`*.rs` 路径/行号/符号）均为档案态蓝本——tag rust-oracle-freeze（2026-10-05 删区），现为本仓自主基线。

///|
fn codes_to_str(bytes : Bytes) -> String {
  let codes : Array[Int32] = []
  for i = 0; i < bytes.length(); i = i + 1 {
    codes.push(bytes[i].to_int())
  }
  let sb = StringBuilder()
  for c in codes {
    sb.write_char(c.unsafe_to_char())
  }
  sb.to_string()
}

///|
/// executor 段一锚：栈 / 算术（溢出 trap 语义）/ run 返回值。
/// 直驱最小程序（批二号 wbtest 形态——对齐 Rust `executor/mod.rs:358-`
/// 的 set_test_code 直驱单测）。
fn code_of(insts : Array[@opcode.Instruction]) -> Array[@opcode.Instruction] {
  insts
}

///|
fn instr(op : @opcode.OpCode, operand : Int32) -> @opcode.Instruction {
  @opcode.Instruction::new(op, operand, @source.SourceLoc::new(1, 1))
}

///|
/// 逐步跑完（P0 观测落闸，#176，2026-11-02）：`run` 全速态自此不记
/// last_accessed_vars——本文件两处「run 后断言最近访问记录」的观测内容语义
/// 锚改走逐步形态（出口语义复刻 run：Finished → final_return_value /
/// 其余 → 0），断言内容逐字不动。
fn run_stepping(vm : VitroVM) -> Int32 {
  while true {
    match vm.step() {
      Finished => return vm.final_return_value()
      Ok => continue
      Trap | Paused | WaitingInput => return 0
    }
  }
  0
}

///|
test "exec_push_add_run_returns_last" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, 40), instr(PushConst, 2), instr(Add, 0)]),
  )
  let ret = vm.run()
  assert_eq(ret, 42)
  assert_true(vm.error.is_empty())
  assert_eq(vm.step_count, 3)
}

///|
/// 有符号加法溢出 → 教学 trap（i64 中转 + 范围检查；INT_MAX + 1）。
test "exec_add_overflow_traps" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, 2147483647), instr(PushConst, 1), instr(Add, 0)]),
  )
  let r = vm.step()
  let r2 = vm.step()
  assert_true(r is Ok)
  assert_true(r2 is Ok)
  let r3 = vm.step()
  assert_true(r3 is Trap)
  // #517 P3-15：溢出 trap 升格 [overflow] 前缀 + E3097 码（形态对齐
  // E3086/E3088 家族——修前裸文本单句）
  assert_eq(
    vm.error,
    "[overflow] 整数加法溢出 (E3097)：两个很大的正数（或很小的负数）相加超出了 int 能表示的范围。\n\n[cause] 原因：有符号整数溢出在 C 中是未定义行为——Vitro 采用受检语义，溢出即停（可教学观察）而非静默回绕。\n[fix] 检查方法：确认操作数的量级；大数累加请改用 long long。\n[location] 发生在第 1 行 第 1 列",
  )
  assert_eq(vm.trap_code, "E3097")
}

///|
/// U 族回绕：UAdd(2147483647, 1) = -2147483648 位模式（静默回绕不 trap）。
test "exec_uadd_wraps_silently" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, 2147483647), instr(PushConst, 1), instr(UAdd, 0)]),
  )
  ignore(vm.step())
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Ok)
  assert_eq(vm.stack[vm.stack.length() - 1].to_int(), -2147483648)
}

///|
/// 除零 → 教学 trap（format_div_zero_error 文案首段）。
test "exec_div_zero_traps_with_diag" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, 10), instr(PushConst, 0), instr(Div, 0)]),
  )
  ignore(vm.step())
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(
    vm.error.contains(
      "[divide-zero] 除零错误 (E3088)：你试图用 10 除以 0",
    ),
  )
  // 审阅 P3-4 补牙：结构化码随文案（此前只断言文案，去掉 code= 全绿）。
  assert_eq(vm.trap_code, "E3088")
}

///|
/// i64 有符号除/模零 → E3088（审阅 P2-1 红锚先行：DivQ/ModQ 两臂曾漏
/// code= 传参——同族 i32/u32/u64 六臂带码独漏这两臂，且文案是裸串无教学段）。
test "exec_divq_modq_zero_trap_code_e3088" {
  let vm = VitroVM::new()
  vm.stack.push(10L.reinterpret_as_uint64())
  vm.stack.push(0L.reinterpret_as_uint64())
  vm.load_program(code_of([instr(DivQ, 0)]))
  assert_true(vm.step() is Trap)
  assert_eq(vm.trap_code, "E3088", msg="DivQ 除零须带结构化码")
  assert_true(
    vm.error.contains("(E3088)"),
    msg="文案首段须带码（教学段）",
  )
  let vm2 = VitroVM::new()
  vm2.stack.push(10L.reinterpret_as_uint64())
  vm2.stack.push(0L.reinterpret_as_uint64())
  vm2.load_program(code_of([instr(ModQ, 0)]))
  assert_true(vm2.step() is Trap)
  assert_eq(vm2.trap_code, "E3088", msg="ModQ 除零须带结构化码")
  assert_true(
    vm2.error.contains("(E3088)"),
    msg="文案首段须带码（教学段）",
  )
}

///|
/// INT_MIN % -1 先拦截（坑 8：panic 击穿防御的 MoonBit 对应锚）。
test "exec_mod_min_minus_one_traps" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, -2147483648), instr(PushConst, -1), instr(Mod, 0)]),
  )
  ignore(vm.step())
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(vm.error.contains("整数取模溢出"))
}

///|
/// 局部变量往返 + last_accessed_vars 记录（派生索引取名）。
test "exec_local_store_load_roundtrip" {
  let vm = VitroVM::new()
  // 符号表：main 的局部 i @ offset 4
  vm.set_symbols([
    @bytecode.Symbol::{
      name: "i",
      addr: 4U,
      is_local: true,
      ty: @ast.Type::Int(false, false),
      scope_depth: 0,
      func_name: "main",
      decl_line: 1,
    },
  ])
  // 当前帧：locals_base = 0x8000（手动 push，绕过 Call——控制流族段二接线）
  vm.call_stack.push(CallFrame::{
    return_ip: Some(0),
    locals_base: 0x8000U,
    local_count: 1,
    func_name: "main",
    original_stack_top: 0U,
    caller_line: 0,
    local_buffers: [],
  })
  vm.load_program(
    code_of([instr(PushConst, 99), instr(StoreLocal, 4), instr(LoadLocal, 4)]),
  )
  // P0 落闸后观测内容锚走逐步形态（run 态不记 last_accessed_vars）
  let ret = run_stepping(vm)
  assert_eq(ret, 99)
  // last_accessed_vars：最后一步是 LoadLocal（Read）
  assert_eq(vm.last_accessed_vars.length(), 1)
  assert_eq(vm.last_accessed_vars[0].name, "i")
  assert_true(vm.last_accessed_vars[0].access_type is Read)
  // 内存落点：0x8004 = 99
  assert_eq(vm.memory.load_u32(vm.mem_map, 0x8004U), Ok(99U))
}

///|
/// 全局变量往返（GLOBAL_START + offset 编址）。
test "exec_global_store_load" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, 7), instr(StoreGlobal, 8), instr(LoadGlobal, 8)]),
  )
  let ret = vm.run()
  assert_eq(ret, 7)
  assert_eq(vm.memory.load_u32(vm.mem_map, @bytecode.GLOBAL_START + 8U), Ok(7U))
}

///|
/// #177 执行语义锚：全局字节粒度三指令——StoreGlobalByte 只落低 8 位
/// 不越权写相邻字节；LoadGlobalByte i8 符号扩展；LoadGlobalUByte u8
/// 零扩展（对齐 LoadMemByte/LoadMemUByte）。
test "exec_global_byte_ops_extents_and_bounds" {
  let vm = VitroVM::new()
  // 相邻字节预置哨兵 0xC8（offset 1）与 0x7F（offset 5）
  let base = @bytecode.GLOBAL_START
  vm.vm_store_i8(base + 1U, 0xC8, 1, 1)
  vm.vm_store_i8(base + 5U, 0x7F, 1, 1)
  vm.load_program(
    code_of([
      // g0 = 0x130 → 只落低 8 位 0x30；g1 读 0xC8 → 符号扩展 -56
      instr(PushConst, 0x130),
      instr(StoreGlobalByte, 0),
      instr(LoadGlobalByte, 1),
    ]),
  )
  // P0 落闸后观测内容锚走逐步形态（run 态不记 last_accessed_vars）
  let ret = run_stepping(vm)
  // 最后一步 LoadGlobalByte(0xC8) → -56（i8 符号扩展）
  assert_eq(ret, -56)
  // 写侧：g0 只写 1 字节 0x30，g1 的 0xC8 哨兵不被 4 字节写窗抹掉
  assert_eq(vm.vm_load_i8(base + 0U, 1, 1), 0x30)
  assert_eq(vm.vm_load_i8(base + 1U, 1, 1), -56)
  // g5 哨兵完好（StoreGlobalByte(offset 0) 越权面外）
  assert_eq(vm.vm_load_i8(base + 5U, 1, 1), 0x7F)
  // 读侧：LoadGlobalUByte 对同一字节零扩展 → 200
  let vm2 = VitroVM::new()
  vm2.vm_store_i8(base + 1U, -56, 1, 1)
  vm2.load_program(code_of([instr(LoadGlobalUByte, 1)]))
  assert_eq(vm2.run(), 200)
  // 观测面（last_accessed_vars 每步重置）：最后一步 LoadGlobalByte 推 Read
  assert_eq(vm.last_accessed_vars.length(), 1)
  assert_eq(vm.last_accessed_vars[0].access_type is Read, true)
}

///|
/// StepEvent：断点暂停（Paused）+ vis 事件行命中 + 环形上限。
test "exec_step_event_breakpoint_and_vis" {
  let vm = VitroVM::new()
  vm.breakpoints.insert(5)
  vm.set_vis_event_lines([(5, 2, "compare")])
  vm.load_program(code_of([instr(StepEvent, 3), instr(StepEvent, 5)]))
  let r1 = vm.step()
  assert_true(r1 is Ok)
  assert_eq(vm.current_line, 3)
  let r2 = vm.step()
  assert_true(r2 is Paused)
  assert_true(vm.paused)
  assert_eq(vm.current_line, 5)
  // vis 事件命中（行 5 带 ty=2/context）
  assert_eq(vm.vis_event_queue.length(), 1)
  assert_eq(vm.vis_event_queue[0].context, "compare")
  assert_eq(vm.vis_event_queue[0].ty, 2)
}

///|
/// vis 事件环形上限（1024 丢最旧）。
test "exec_vis_event_ring_limit" {
  let vm = VitroVM::new()
  vm.set_vis_event_lines([(1, 1, "ctx")])
  let code : Array[@opcode.Instruction] = []
  for i = 0; i < 1100; i = i + 1 {
    code.push(instr(StepEvent, 1))
  }
  vm.load_program(code)
  for i = 0; i < 1100; i = i + 1 {
    match vm.step() {
      Ok => ()
      _ => fail("无断点不应中断（第 \{i} 步）")
    }
  }
  assert_eq(vm.vis_event_queue.length(), 1024)
}

///|
/// TrapBounds（修正版）：越界 → Trap + 数组名诊断。
test "exec_trap_bounds_symbol_diag_v2" {
  let vm = VitroVM::new()
  vm.set_symbols([
    @bytecode.Symbol::{
      name: "a",
      addr: 4U,
      is_local: true,
      ty: @ast.Type::Array(@ast.Type::Int(false, false), 4, [], false, false, []),
      scope_depth: 0,
      func_name: "main",
      decl_line: 1,
    },
  ])
  vm.call_stack.push(CallFrame::{
    return_ip: Some(0),
    locals_base: 0x8000U,
    local_count: 1,
    func_name: "main",
    original_stack_top: 0U,
    caller_line: 0,
    local_buffers: [],
  })
  vm.load_program(code_of([instr(PushConst, 4), instr(TrapBounds, 0)]))
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(
    vm.error.contains(
      "[deny] 数组越界 (E3086)：你访问了 a[4]，但数组 'a' 只有 4 个元素",
    ),
  )
}

///|
/// max_steps 无限循环保险丝（步数超限 trap）。
test "exec_max_steps_fuse" {
  let vm = VitroVM::new()
  vm.set_max_steps(10)
  let code : Array[@opcode.Instruction] = []
  for i = 0; i < 20; i = i + 1 {
    code.push(instr(Nop, 0))
  }
  vm.load_program(code)
  let mut trapped = false
  for i = 0; i < 15; i = i + 1 {
    match vm.step() {
      Trap => {
        trapped = true
        break
      }
      Ok => ()
      _ => fail("不期待的其他结果（第 \{i} 步）")
    }
  }
  assert_true(trapped)
  assert_true(
    vm.error.contains("[step-limit] 程序执行步数达到预算上限"),
  )
  // SWEEP1 #443 C4（PR #488 审阅 P3-2）：E3091 发射端锚——码位单源在此，
  // cli 侧 rc=3 判定（STEP_LIMIT_TRAP_CODE）与 error_catalog 卡片全靠它。
  // 摘掉 exec_step 超限臂的 code="E3091" 修前全绿（vm 108 / cli 29），
  // 唯一拦截面是 vitro_cli_smoke A 组三臂——发射端零单元锚
  assert_eq(vm.trap_code, "E3091")
}

///|
/// 栈下溢：Pop 空栈 → trap（首错文案）。
test "exec_stack_underflow_traps" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(Pop, 0)]))
  let r = vm.step()
  assert_true(r is Trap)
  assert_eq(vm.error, "运行时错误：栈下溢")
}

///|
/// Memcpy/Memset 弹参序与结果（受检通道 + 指针压回）。
test "exec_memcpy_memset" {
  let vm = VitroVM::new()
  // Memset 压入序（栈顶 = 弹参序首）：size → value → ptr
  vm.load_program(
    code_of([
      instr(PushConst, 8),
      instr(PushConst, 0x42),
      instr(PushConst, 0x6000),
      instr(Memset, 0),
    ]),
  )
  let ret = vm.run()
  assert_eq(ret, 0x6000) // 指针压回（返回值=栈顶）
  // 8 字节全 0x42
  for k = 0; k < 8; k = k + 1 {
    assert_eq(
      vm.memory.load_i8(vm.mem_map, 0x6000U + k.reinterpret_as_uint()),
      Ok(0x42),
    )
  }
  // Memcpy 0x6010 <- 0x6000, n=4：栈序 dest,src,n
  vm.ip = 0
  vm.stack.clear()
  vm.error = ""
  // Memcpy 压入序：n → src → dest（dest 栈顶，弹参序 dest/src/n）
  vm.load_program(
    code_of([
      instr(PushConst, 4),
      instr(PushConst, 0x6000),
      instr(PushConst, 0x6010),
      instr(Memcpy, 0),
    ]),
  )
  let ret2 = vm.run()
  assert_eq(ret2, 0x6010)
  assert_eq(vm.memory.load_u32(vm.mem_map, 0x6010U), Ok(0x42424242U))
}

///|
/// fail loud 剩余面（控制流接线后）：CallHost 的 host 分发（批三号）与
/// C# 三件（CS 批）。
test "exec_unwired_opcodes_fail_loud" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(CallHost, 200)])) // 路由外 id
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(vm.error.contains("CallHost 未知 id=200"))
  // C# 三件（CS 批语义，零发射契约）
  let vm3 = VitroVM::new()
  vm3.load_program(code_of([instr(Throw, 0)]))
  let r3 = vm3.step()
  assert_true(r3 is Trap)
  assert_true(vm3.error.contains("C# 异常指令被执行（Throw）"))
}

///|
/// **P1-1 符号扩展锚（审阅修复批）**：PushConst(-1) 落栈必须是
/// 0xFFFFFFFFFFFFFFFF（oracle `as u64` 符号扩展；修复前本实现零扩展落
/// 0x00000000FFFFFFFF）。栈顶原始索引进 TrapBounds 的负索引分支——
/// 诊断文案必须给「索引 -1」而非「索引 4294967295」。
test "exec_push_const_negative_sign_extension" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(PushConst, -1)]))
  ignore(vm.step())
  assert_eq(vm.stack[0], 18446744073709551615UL)
}

///|
/// P1-1 文案锚：负索引经 TrapBounds 字面量形态（operand=-4 → size 4）
/// 诊断「索引 -1 超出了合法范围 0~3」（栈上符号扩展位模式 → i64 解释 -1）。
test "exec_trap_bounds_negative_index_diag" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(PushConst, -1), instr(TrapBounds, -4)]))
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(
    vm.error.contains(
      "[deny] 数组越界 (E3086)：索引 -1 超出了合法范围 0~3。",
    ),
  )
}

///|
/// P1-1 位模式锚：SplitQ 拆 -1 的两个半字均符号扩展（oracle 同形——
/// 修复前零扩展落 0x00000000FFFFFFFF ×2）。
test "exec_split_q_negative_halves_sign_extended" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([
      instr(PushConstQ, 0), // 占位（PushConstQ 段二接线——改用直接压栈形态）
    ]),
  )
  // 直接压 -1 再 SplitQ（绕过未接线的常量池指令）
  vm.stack.clear()
  vm.stack.push(18446744073709551615UL)
  vm.ip = 0
  vm.load_program(code_of([instr(SplitQ, 0)]))
  let r = vm.step()
  assert_true(r is Ok)
  assert_eq(vm.stack.length(), 2)
  assert_eq(vm.stack[0], 18446744073709551615UL)
  assert_eq(vm.stack[1], 18446744073709551615UL)
}

///|
/// Neg 溢出拦截锚（P3-2 补锚：修复前该分支无测试覆盖）。
test "exec_neg_overflow_traps" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(PushConst, -2147483648), instr(Neg, 0)]))
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  // #517 P3-15 连坐：句号形态变 (E3097) 形态
  assert_true(vm.error.contains("整数取反溢出 (E3097)：-INT_MIN"))
  assert_eq(vm.trap_code, "E3097")
}

///|
/// 局部访存上下界预检锚（P3-2 补锚）：operand 使地址越过 NULL 陷阱区 /
/// 上界 → 「LoadLocal: 地址越界」预检文案（非 MemFault 渲染路径）。
test "exec_local_bounds_precheck_traps" {
  // 下界：locals_base(0x8000) + operand(-0x8000) = 0 → NULL 区
  let vm = VitroVM::new()
  vm.call_stack.push(CallFrame::{
    return_ip: Some(0),
    locals_base: 0x8000U,
    local_count: 1,
    func_name: "main",
    original_stack_top: 0U,
    caller_line: 0,
    local_buffers: [],
  })
  vm.load_program(code_of([instr(LoadLocal, -32768)]))
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(vm.error.contains("LoadLocal: 地址越界"))
  // 上界：locals_base(0xFFFF0) + operand(0x20) 越过 MEM_SIZE
  let vm2 = VitroVM::new()
  vm2.call_stack.push(CallFrame::{
    return_ip: Some(0),
    locals_base: 0xFFFF0U,
    local_count: 1,
    func_name: "main",
    original_stack_top: 0U,
    caller_line: 0,
    local_buffers: [],
  })
  vm2.load_program(code_of([instr(StoreLocalD, 32)]))
  let r2 = vm2.step()
  assert_true(r2 is Trap)
  assert_true(vm2.error.contains("StoreLocalD: 地址越界"))
}

///|
/// UAdd 负值符号扩展锚：UAdd(-1, -1) = -2（回绕）→ 落栈 0xFFFF...FF
/// 的 i64 位形（修复前零扩展落 0x00000000FFFFFFFE）。
test "exec_uadd_negative_sign_extension" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, -1), instr(PushConst, -1), instr(UAdd, 0)]),
  )
  let _ = vm.run()
  assert_eq(vm.stack[0], 18446744073709551614UL) // -2 符号扩展
}

///|
/// BitAnd 负结果符号扩展锚：-1 & 0xFFFFFFF0 = 0xFFFFFFF0（负）→ 落栈
/// 0xFFFFFFFFFFFFFFF0（修复前零扩展落 0x00000000FFFFFFF0）。
test "exec_bitand_negative_result_sign_extended" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, -1), instr(PushConst, -16), instr(BitAnd, 0)]),
  )
  let _ = vm.run()
  assert_eq(vm.stack[0], 18446744073709551600UL) // 0xFFFF...FFF0
}

///|
/// 二轮审阅补漏锚：LoadMem 负值符号扩展（与 LoadLocal 同型——修复前
/// 零扩展落 4294967295）。种子经 StoreMem 写 -1 再 LoadMem 读回。
test "exec_loadmem_negative_sign_extension" {
  let vm = VitroVM::new()
  // 堆区直接写 -1（绕过未接线的 host malloc——受检直写 0x6000）
  guard vm.memory.store_u32(vm.mem_map, 0x6000U, 0xFFFFFFFFU) is Ok(_) else {
    fail("种子写入必须成功")
  }
  vm.load_program(code_of([instr(PushConst, 0x6000), instr(LoadMem, 0)]))
  let r = vm.run()
  assert_eq(r, -1) // run 返回低 32 位符号解释
  assert_eq(vm.stack[0], 18446744073709551615UL) // 栈上位模式 = 符号扩展
}

///|
/// 二轮审阅补漏锚（**可达文案分叉**）：LoadMem 读出 -1 → TrapBounds(-4)
/// 诊断必须给「索引 -1」（a[*p] 形状——修复前给「索引 4294967295」）。
test "exec_loadmem_trap_bounds_negative_diag" {
  let vm = VitroVM::new()
  guard vm.memory.store_u32(vm.mem_map, 0x6000U, 0xFFFFFFFFU) is Ok(_) else {
    fail("种子写入必须成功")
  }
  vm.load_program(
    code_of([instr(PushConst, 0x6000), instr(LoadMem, 0), instr(TrapBounds, -4)]),
  )
  ignore(vm.step())
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(
    vm.error.contains(
      "[deny] 数组越界 (E3086)：索引 -1 超出了合法范围 0~3。",
    ),
  )
}

///|
/// 二轮审阅补漏锚：Div/Mod 负商/负余数符号扩展（-7/2 = -3、-7%2 = -1；
/// 修复前零扩展落 4294967293 / 4294967295）。
test "exec_div_mod_negative_sign_extension" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, -7), instr(PushConst, 2), instr(Div, 0)]),
  )
  let _ = vm.run()
  assert_eq(vm.stack[0], 18446744073709551613UL) // -3 符号扩展
  let vm2 = VitroVM::new()
  vm2.load_program(
    code_of([instr(PushConst, -7), instr(PushConst, 2), instr(Mod, 0)]),
  )
  let _ = vm2.run()
  assert_eq(vm2.stack[0], 18446744073709551615UL) // -1 符号扩展
}

///|
/// F 族（f32）锚：位模式进出 + 除零 trap + 比较 IEEE 精确。
/// 1.5f 位 = 0x3FC00000 = 1069547520；2.5f + 1.25f = 3.75f（0x40700000）。
test "exec_float_family_arith_and_divzero" {
  let vm = VitroVM::new()
  // PushConstF(1069547520)=1.5f；AddF(1.5f + 1.25f(0x3FA00000=1066197248)) = 2.75f
  vm.load_program(
    code_of([
      instr(PushConstF, 1069547520),
      instr(PushConstF, 1067450368),
      instr(AddF, 0),
    ]),
  )
  let r = vm.run()
  // 2.75f 位 = 0x40300000 = 1076887552（python struct.pack 实算）；run 返回低 32 位符号解释（正数同值）
  assert_eq(r, 1076887552)
  assert_eq(vm.stack[0], 1076887552UL)
  // 除零 → IEEE +inf（#163 2026-10-21：Annex F 定义行为，旧教学 trap
  // 系照搬 oracle 退役后收编——1.0f/0.0f 位 = 0x7F800000 = 2139095040）
  let vm2 = VitroVM::new()
  vm2.load_program(
    code_of([
      instr(PushConstF, 1065353216), // 1.0f
      instr(PushConstF, 0), // 0.0f
      instr(DivF, 0),
    ]),
  )
  ignore(vm2.step())
  ignore(vm2.step())
  let r2 = vm2.step()
  assert_true(r2 is Ok, msg="1.0f/0.0f 不得 Trap（Annex F = +inf）")
  assert_eq(vm2.stack[0], 2139095040UL, msg="应压 +inf(f32) 位 0x7F800000")
}

///|
/// D 族（f64）锚：常量池 + 比较 IEEE 精确（0.1+0.2 != 0.3——浮点教学
/// 核心一课，E1 裁定无容差）。
test "exec_double_family_pool_and_ieee_compare" {
  let vm = VitroVM::new()
  vm.set_f64_constants([0.1, 0.2, 0.3])
  // (0.1 + 0.2) == 0.3 → 0（IEEE 精确比较判假）
  vm.load_program(
    code_of([
      instr(PushConstD, 0),
      instr(PushConstD, 1),
      instr(AddD, 0),
      instr(PushConstD, 2),
      instr(EqD, 0),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 0)
  // 常量索引越界 → trap
  let vm2 = VitroVM::new()
  vm2.set_f64_constants([1.5])
  vm2.load_program(code_of([instr(PushConstD, 5)]))
  let r2 = vm2.step()
  assert_true(r2 is Trap)
  assert_true(vm2.error.contains("f64常量索引越界: 5"))
}

///|
/// Q 族（i64）锚：常量池 + 回绕（不 trap——与 i32 族教学 trap 分口径）+
/// LLONG_MIN/-1 拦截 + CastQ2I 截断。
test "exec_longlong_family_wrap_and_guards" {
  let vm = VitroVM::new()
  // LLONG_MAX + 1 = LLONG_MIN（回绕不 trap）
  vm.set_i64_constants([9223372036854775807L, 1L])
  vm.load_program(
    code_of([instr(PushConstQ, 0), instr(PushConstQ, 1), instr(AddQ, 0)]),
  )
  let r = vm.step()
  let r2 = vm.step()
  let r3 = vm.step()
  assert_true(r is Ok)
  assert_true(r2 is Ok)
  assert_true(r3 is Ok)
  assert_eq(vm.stack[0].reinterpret_as_int64(), -9223372036854775808L)
  // DivQ LLONG_MIN / -1 → trap
  let vm2 = VitroVM::new()
  vm2.stack.push((-9223372036854775808L).reinterpret_as_uint64())
  vm2.stack.push((-1L).reinterpret_as_uint64())
  vm2.load_program(code_of([instr(DivQ, 0)]))
  let r4 = vm2.step()
  assert_true(r4 is Trap)
  assert_true(vm2.error.contains("long long 除法溢出"))
  // CastQ2I 截断：4294967301L → 5（低 32 位）
  let vm3 = VitroVM::new()
  vm3.stack.push((4294967296L + 5L).reinterpret_as_uint64())
  vm3.load_program(code_of([instr(CastQ2I, 0)]))
  let _ = vm3.run()
  assert_eq(vm3.stack[0], 5UL)
}

///|
/// Cast 族锚：CastI2D / CastD2I 饱和 / CastF2I 饱和（探针实证
/// %f64_to_i32_saturate = Rust as i32）。
test "exec_cast_saturate_semantics" {
  let vm = VitroVM::new()
  vm.stack.push(2147483647.5.reinterpret_as_uint64())
  vm.load_program(code_of([instr(CastD2I, 0)]))
  let _ = vm.run()
  assert_eq(vm.stack[0], 2147483647UL) // 饱和到 MAX 而非回绕
  let vm2 = VitroVM::new()
  vm2.stack.push((-2147483648.9).reinterpret_as_uint64())
  vm2.load_program(code_of([instr(CastD2I, 0)]))
  let _ = vm2.run()
  assert_eq(vm2.stack[0].to_int(), -2147483648) // 饱和到 MIN
  let vm3 = VitroVM::new()
  vm3.load_program(code_of([instr(PushConst, 7), instr(CastI2D, 0)]))
  let _ = vm3.run()
  assert_eq(vm3.stack[0].reinterpret_as_double(), 7.0)
}

///|
/// 控制流锚：Call/Ret 完整往返——寄存器保存（func_table 稀疏表 + ip 跳转
/// + 帧压栈 + 参数落局部区 + 返回值压栈 + 栈顶恢复）。
test "exec_call_ret_roundtrip" {
  let vm = VitroVM::new()
  // 函数 3：double(x) = x*2 —— ip=10, local_count=4（**字节单位且 4 对齐**——
  // codegen 契约；1 个 int 参数 = 4 字节）
  assert_true(
    vm.register_function(3, @bytecode.FuncMeta::{
      ip: 10,
      arg_count: 1,
      param_count: 1,
      local_count: 4,
      param_sizes: [1],
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  assert_true(vm.register_function_name(3, "double"))
  // 主流程（ip 0..）：PushConst 21; Call 3; [fn 体 ip10: LoadLocal 0; PushConst 2; Mul; Ret]
  let code : Array[@opcode.Instruction] = []
  code.push(instr(PushConst, 21))
  code.push(instr(Call, 3))
  code.push(instr(Ret, 0))
  while code.length() < 10 {
    code.push(instr(Nop, 0))
  }
  code.push(instr(LoadLocal, 0))
  code.push(instr(PushConst, 2))
  code.push(instr(Mul, 0))
  code.push(instr(Ret, 0))
  vm.load_program(code)
  let r = vm.run()
  assert_eq(r, 42)
  // 帧已弹空、栈只余返回值
  assert_eq(vm.call_stack.length(), 0)
  assert_eq(vm.stack.length(), 1)
}

///|
/// 控制流锚：JumpIfZero 回边循环——0+1+2+...+4 = 10（倒计数形状）。
test "exec_jump_if_zero_loop" {
  let vm = VitroVM::new()
  // 布局（手工汇编）：
  // 0: PushConst 0        ; sum
  // 1: StoreGlobal 0      ; sum -> g0
  // 2: PushConst 4        ; i = 4（倒计数）
  // 3: StoreGlobal 4      ; i -> g4
  // 4: LoadGlobal 4       ; loop: i
  // 5: JumpIfZero 14      ; i==0 → 出口
  // 6: LoadGlobal 0       ; sum
  // 7: LoadGlobal 4       ; i
  // 8: Add
  // 9: StoreGlobal 0      ; sum += i
  // 10: LoadGlobal 4
  // 11: PushConst 1
  // 12: Sub
  // 13: StoreGlobal 4     ; i -= 1
  // 13 后接 Jump 4？—— 直接顺序回 4 不行（需显式 Jump）。改布局：12: Sub; 13: StoreGlobal 4; 14: Jump 4；出口挪 15
  let code : Array[@opcode.Instruction] = []
  code.push(instr(PushConst, 0))
  code.push(instr(StoreGlobal, 0))
  code.push(instr(PushConst, 4))
  code.push(instr(StoreGlobal, 4))
  // loop head @4
  code.push(instr(LoadGlobal, 4))
  code.push(instr(JumpIfZero, 15))
  code.push(instr(LoadGlobal, 0))
  code.push(instr(LoadGlobal, 4))
  code.push(instr(Add, 0))
  code.push(instr(StoreGlobal, 0))
  code.push(instr(LoadGlobal, 4))
  code.push(instr(PushConst, 1))
  code.push(instr(Sub, 0))
  code.push(instr(StoreGlobal, 4))
  code.push(instr(Jump, 4))
  // exit @16: LoadGlobal 0
  code.push(instr(LoadGlobal, 0))
  vm.load_program(code)
  let r = vm.run()
  assert_eq(r, 10)
  assert_eq(vm.memory.load_u32(vm.mem_map, @bytecode.GLOBAL_START), Ok(10U))
}

///|
/// 控制流锚：调用深度上限（V-P1-10——递归无终止条件时可控 trap）。
test "exec_call_depth_limit_traps" {
  let vm = VitroVM::new()
  // V-P1-10 下限 16 兜底（2026-09-29 审阅 P2 连坐翻转）：传 8 被
  // clamp 到 16（Rust state.rs limit.max(16) 同形——8 层文案是无
  // clamp 期的旧锁值），trap 文案随之报 16 层
  vm.set_call_depth_limit(8)
  // 函数 0：无限自递归 f(){ f(); }
  assert_true(
    vm.register_function(0, @bytecode.FuncMeta::{
      ip: 1,
      arg_count: 0,
      param_count: 0,
      local_count: 0,
      param_sizes: [],
      return_type: @ast.Type::Void(false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  let code : Array[@opcode.Instruction] = []
  code.push(instr(Call, 0)) // 0: 入口
  code.push(instr(Call, 0)) // 1: f 体 = 自递归
  code.push(instr(Ret, 0))
  vm.load_program(code)
  let r = vm.run()
  // 深度超限 → Trap（run 返 0）
  assert_eq(r, 0)
  assert_true(
    vm.error.contains("调用深度超过上限（16 层）"),
    msg="8 被 16 兜底（V-P1-10 连坐翻转）",
  )
}

///|
/// 控制流锚：CallPtr（函数指针经栈传索引调用）。
test "exec_call_ptr" {
  let vm = VitroVM::new()
  assert_true(
    vm.register_function(5, @bytecode.FuncMeta::{
      ip: 4,
      arg_count: 0,
      param_count: 0,
      local_count: 0,
      param_sizes: [],
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  let code : Array[@opcode.Instruction] = []
  code.push(instr(PushConst, 5)) // 函数索引
  code.push(instr(CallPtr, 0))
  code.push(instr(Ret, 0))
  code.push(instr(Nop, 0))
  code.push(instr(PushConst, 7)) // fn 体 @4
  code.push(instr(Ret, 0))
  vm.load_program(code)
  let r = vm.run()
  assert_eq(r, 7)
  // 越界索引 → trap
  let vm2 = VitroVM::new()
  vm2.load_program(code_of([instr(PushConst, 999), instr(CallPtr, 0)]))
  ignore(vm2.step())
  let r2 = vm2.step()
  assert_true(r2 is Trap)
  assert_true(vm2.error.contains("CallPtr: 函数指针索引 999 越界"))
}

///|
/// 控制流锚：宿主回调哨兵（return_ip = None 的帧 Ret → 恢复栈顶 +
/// 压返回值 + Finished——qsort/bsearch 回调协议的 VM 侧形态）。
test "exec_host_callback_sentinel_ret" {
  let vm = VitroVM::new()
  let top_before = vm.mem_stack_top
  vm.mem_stack_top = 0xFF00U // 模拟回调现场的较低栈顶
  vm.call_stack.push(CallFrame::{
    return_ip: None, // 哨兵
    locals_base: 0xFF00U,
    local_count: 0,
    func_name: "cmp",
    original_stack_top: 0xFF40U,
    caller_line: 0,
    local_buffers: [],
  })
  vm.load_program(
    code_of([
      instr(PushConst, -1), // cmp 返回 -1
      instr(Ret, 0),
    ]),
  )
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Finished) // 哨兵帧 Ret = 整个宿主回调收尾
  assert_eq(vm.mem_stack_top, 0xFF40U) // original_stack_top 恢复
  assert_eq(vm.stack.length(), 1)
  assert_eq(vm.stack[0].reinterpret_as_int64(), -1L) // 返回值符号扩展压栈
  ignore(top_before)
}

///|
/// 控制流锚：RetVoid 不弹返回值 + 顶层 Ret/RetVoid = Finished。
test "exec_retvoid_and_top_level" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(Ret, 0)]))
  let r = vm.step()
  assert_true(r is Finished)
  let vm2 = VitroVM::new()
  vm2.load_program(code_of([instr(PushConst, 1), instr(RetVoid, 0)]))
  ignore(vm2.step())
  let r2 = vm2.step()
  assert_true(r2 is Finished)
  assert_eq(vm2.stack.length(), 1) // RetVoid 不取返回值
}

///|
/// 控制流锚：Jump 目标越界 trap（负值与超长两形态）。
test "exec_jump_out_of_range_traps" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(Jump, 99)]))
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(vm.error.contains("Jump 目标越界：99"))
}

///|
/// 红锚（2026-09-26 e1_va_copy 缺陷批）：**void host 函数调用后值栈必须
/// 平衡**——`no_reply()`（value=None）语义 = 不压值，apply_reply 曾无条件
/// 压 0（`None => 0UL`），每次调用泄露一个幽灵 0；该泄露只在「调用后栈上
/// 仍有更早压入的元素待读」的嵌套形态暴露（e1_va_copy 的
/// `printf("%.1f %.1f", sum_twice(2,...), sum_twice(3,...))` 形态），
/// 裸调用（独立语句）静默无害——故 30 例抽样零覆盖、全量 601 首轮暴露。
/// 本锚用 va_end（id 142，Rust `misc.rs:587` 弹 1 不 push——纯 pop 不碰
/// 内存，无 trap 面）直驱：压 1 实参 → CallHost 142 → 栈必须回到 0
/// （修复前为 1）。
test "host_void_call_stack_balance" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([
      instr(PushConst, 0), // va_end 的 ap_addr 实参（只被 pop，不解引用）
      instr(CallHost, 142),
      instr(PushConst, 4242),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 4242)
  // 修复前栈为 [幽灵0, 4242]（长度 2）；修复后仅剩末尾哨兵 [4242]
  assert_eq(
    vm.stack.length(),
    1,
    msg="void host 调用后不得残留幽灵值",
  )
}

///|
/// 批三号第一段锚：ctype/math/内存族/exit 族经 CallHost 分发的完整协议。
/// host id 来自 Rust host_func_id 常量表（ctype 42-55 等）。
test "host_dispatch_ctype_math_exit" {
  // isdigit('5') = 1
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, '5'.to_int()), instr(CallHost, 42)]),
  )
  let r = vm.run()
  assert_eq(r, 1)
  // sqrt(2.0) 位往返（f64 位模式进出）
  let vm2 = VitroVM::new()
  vm2.stack.push(2.0.reinterpret_as_uint64())
  vm2.load_program(code_of([instr(CallHost, 72)]))
  let _ = vm2.run()
  assert_eq(vm2.stack[0].reinterpret_as_double(), 1.4142135623730951)
  // pow 弹参序：pow(2.0, 10.0) = 1024（x 先弹——栈序 y 先压 x 后压）
  let vm3 = VitroVM::new()
  vm3.load_program(
    code_of([
      instr(PushConstD, 0), // y = 10.0（常量池占位——直接压栈更直接，改用下方直压）
    ]),
  )
  vm3.stack.clear()
  vm3.stack.push(10.0.reinterpret_as_uint64()) // y（先压）
  vm3.stack.push(2.0.reinterpret_as_uint64()) // x（后压=栈顶）
  vm3.ip = 0
  vm3.load_program(code_of([instr(CallHost, 73)]))
  let _ = vm3.run()
  assert_eq(vm3.stack[0].reinterpret_as_double(), 1024.0)
  // atan2 弹参序（非对称实参——三轮审阅 P3：对称实参零判别力）：
  // atan2(y=2, x=1) = 1.1071…（y 先弹——栈序 x 先压 y 后压；翻转会得 0.4636…）
  let vm4 = VitroVM::new()
  vm4.stack.push(1.0.reinterpret_as_uint64()) // x（先压）
  vm4.stack.push(2.0.reinterpret_as_uint64()) // y（后压=栈顶）
  vm4.load_program(code_of([instr(CallHost, 111)]))
  let _ = vm4.run()
  assert_eq(vm4.stack[0].reinterpret_as_double(), 1.1071487177940904)
  // fmod 弹参序（非对称，三轮审阅 P1-1：修复前算成 fmod(7.5,2)=1.5）：
  // fmod(x=2, y=7.5) = 2（先弹 x——栈序 y 先压 x 后压）
  let vm6 = VitroVM::new()
  vm6.stack.push(7.5.reinterpret_as_uint64()) // y（先压）
  vm6.stack.push(2.0.reinterpret_as_uint64()) // x（后压=栈顶）
  vm6.load_program(code_of([instr(CallHost, 105)]))
  let _ = vm6.run()
  assert_eq(vm6.stack[0].reinterpret_as_double(), 2.0)
  // exit(42)：finished + exit_code
  let vm5 = VitroVM::new()
  vm5.load_program(code_of([instr(PushConst, 42), instr(CallHost, 38)]))
  let r5 = vm5.step() // PushConst
  let r6 = vm5.step() // CallHost：exit 当步 Ok（finished 已置位）
  assert_true(r5 is Ok)
  assert_true(r6 is Ok)
  assert_true(vm5.finished)
  assert_eq(vm5.exit_code, 42)
  let r7 = vm5.step() // 此后每步 Finished
  assert_true(r7 is Finished)
}

///|
/// malloc/free 经 CallHost：分配 → 值栈弹 size → 地址压回 → free 三态。
test "host_dispatch_malloc_free" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(PushConst, 16), instr(CallHost, 2)]))
  let r = vm.run()
  // 堆起点（无 argv/global_data_end 推移 = HEAP_START 0x5000）
  assert_eq(r, 0x5000)
  assert_eq(vm.mem_map.regions_len(), 1)
  // free：Double-Free → E3061 trap
  vm.stack.push(0x5000UL)
  vm.ip = 0
  vm.error = ""
  vm.load_program(code_of([instr(CallHost, 3)]))
  let _ = vm.run() // 第一次 free 正常
  assert_eq(vm.error, "")
  vm.stack.push(0x5000UL)
  vm.ip = 0
  vm.error = ""
  vm.load_program(code_of([instr(CallHost, 3)]))
  let r2 = vm.run()
  assert_eq(r2, 0)
  // E3061 Double-Free（三轮审阅 P3：此前 || !error.is_empty() 的兜底使
  // 前四项成死代码——收紧为精确断言）
  assert_true(vm.error.contains("E3061"))
  assert_true(
    vm.error.contains("重复释放") ||
    vm.error.contains("Double-Free") ||
    vm.error.contains("已被释放"),
  )
  // 精确文案由 host 层锚覆盖——此处锚定「二次 free 必产 trap」
  assert_true(!vm.error.is_empty())
}

///|
/// `apply_reply` 的 note 去重是**全量同文本**（批五 note 无界治理：S9 解除
/// oracle 照搬——oracle 仅对 heap_exhausted 查重，malloc(0) 等附注每次都
/// 推，循环调用下 note 通道无界；host 层附注文案全为固定文本，同文本去重
/// 后条数 = 文案种类数，天然有界）。
test "apply_reply_note_dedup_all_text" {
  let vm = VitroVM::new()
  let r : @host.HostMemReply = @host.HostMemReply::{
    value: Some(0UL),
    note: Some("[warning] malloc(0) 返回 NULL。"),
    trap: None,
    trap_code: "",
  }
  vm.apply_reply(r)
  vm.apply_reply(r)
  assert_eq(
    vm.output.chunks_of(@host.OutputKind::Note).length(),
    1,
    msg="同文本附注只推一次（第二次被去重）",
  )
  // 不同文本不受影响
  vm.apply_reply(@host.HostMemReply::{
    value: None,
    note: Some("另一条附注"),
    trap: None,
    trap_code: "",
  })
  assert_eq(
    vm.output.chunks_of(@host.OutputKind::Note).length(),
    2,
    msg="不同文本各成一段",
  )
}

///|
/// abort/assert_fail/unreachable 三件。
test "host_dispatch_exit_family" {
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(CallHost, 116)]))
  let r = vm.step() // CallHost：abort 当步 Ok
  assert_true(r is Ok)
  assert_true(vm.finished)
  assert_eq(vm.exit_code, 134)
  let r_next = vm.step()
  assert_true(r_next is Finished)
  assert_true(
    vm.output.has_note(@utf8.encode("[abort] 程序异常终止 (SIGABRT)\n")),
  )
  let vm2 = VitroVM::new()
  vm2.load_program(code_of([instr(CallHost, 125)]))
  let r2 = vm2.step() // assert_fail 当步 Ok + finished
  assert_true(r2 is Ok)
  assert_true(vm2.finished)
  assert_eq(vm2.exit_code, 1)
  let r2_next = vm2.step()
  assert_true(r2_next is Finished)
  let vm3 = VitroVM::new()
  vm3.load_program(code_of([instr(CallHost, 144)]))
  let r3 = vm3.step()
  assert_true(r3 is Trap)
  assert_true(vm3.error.contains("unreachable"))
}

///|
/// putchar/OUTPUT 输出族 + rand/srand。
test "host_dispatch_output_and_rand" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConst, 'A'.to_int()), instr(CallHost, 34)]),
  )
  let _ = vm.run()
  assert_eq(vm.output.chunks_of(@host.OutputKind::Stdout).length(), 1)
  // rand 直调单元锚（**遮蔽死面的单元语义锚**——三轮审阅 P2-2：真实程序
  // 里 rand 被 Bytecode Libc 预注册遮蔽走 `Call 1014`（__rand_seed=1，
  // 首值 16838）；本臂是 host 直调形态的 LCG seed 42 首值 3611——与
  // host 层锚同值，判 host_rand 接线本身）
  let vm2 = VitroVM::new()
  vm2.load_program(code_of([instr(CallHost, 35)]))
  let r2 = vm2.run()
  assert_eq(r2, 3611)
}

///|
/// NegF 零符号锚（三轮审阅 P1-2）：-0.0f 位 = 0x80000000 = 2147483648
/// （修复前 0.0f - 0.0f = +0.0f 丢符号落 0）。
test "exec_negf_zero_sign" {
  let vm = VitroVM::new()
  vm.stack.push(0UL) // +0.0f 位
  vm.load_program(code_of([instr(NegF, 0)]))
  let r = vm.step()
  assert_true(r is Ok)
  assert_eq(vm.stack[0], 2147483648UL) // 0x80000000（符号位保留）
}

///|
/// 堆耗尽附注去重锚（三轮审阅 P2-1）：连续多次超限 malloc 只产一条
/// heap_exhausted 附注（oracle report_heap_exhausted 的 contains 去重；
/// 修复前每次都推——3 次给 3 条）。
test "host_dispatch_heap_exhausted_note_dedup" {
  let vm = VitroVM::new()
  // 巨尺寸 malloc（> 1MB）→ 堆耗尽 → NULL + 附注；连续三次
  for k = 0; k < 3; k = k + 1 {
    vm.ip = 0
    vm.error = ""
    vm.load_program(code_of([instr(PushConst, 2000000), instr(CallHost, 2)]))
    let _ = vm.run()
    assert_eq(vm.stack[vm.stack.length() - 1], 0UL) // NULL
  }
  let notes = vm.output.chunks_of(@host.OutputKind::Note)
  let exhausted = notes.filter(fn(b) { b.length() > 0 && b[0] == b'[' })
  assert_eq(exhausted.length(), 1, msg="堆耗尽附注必须去重到 1 条")
}

///|
/// 二段分发锚：字符串族（strlen/strcmp 经 CallHost 全协议）。
test "host2_string_family" {
  // 堆区写 "hi\0" → strlen = 2
  let vm = VitroVM::new()
  guard vm.memory.store_u32(vm.mem_map, 0x6000U, 0x00006968U) is Ok(_) else {
    fail("种子")
  }
  vm.load_program(code_of([instr(PushConst, 0x6000), instr(CallHost, 30)]))
  let r = vm.run()
  assert_eq(r, 2)
  // strcmp("hi","hi") = 0
  let vm2 = VitroVM::new()
  guard vm2.memory.store_u32(vm2.mem_map, 0x6000U, 0x00006968U) is Ok(_) else {
    fail("种子")
  }
  vm2.load_program(
    code_of([
      instr(PushConst, 0x6000),
      instr(PushConst, 0x6000),
      instr(CallHost, 32),
    ]),
  )
  let r2 = vm2.run()
  assert_eq(r2, 0)
}

///|
/// 二段锚：义务②（strcpy 栈缓冲溢出——spans 从 call_stack 展平）。
/// 帧 local_buffers 含 buf@offset4 size8（base 0x8000 → span 0x8004..0x800C）；
/// strcpy 写 12 字节（"hello world"+NUL）到 0x8004 → E3070 trap。
test "host2_strcpy_stack_buffer_guard" {
  let vm = VitroVM::new()
  guard vm.memory.store_u32(vm.mem_map, 0x6000U, 0x6C6C6568U) is Ok(_) else {
    fail("种子 hi..")
  }
  // 造 12 字节长串 "aaaaaaaaaaa\0" @0x6000
  for k = 0; k < 11; k = k + 1 {
    guard vm.memory.store_i8(
        vm.mem_map,
        0x6000U + k.reinterpret_as_uint(),
        'a'.to_int(),
      )
      is Ok(_) else {
      fail("种子")
    }
  }
  guard vm.memory.store_i8(vm.mem_map, 0x600BU, 0) is Ok(_) else { fail("NUL") }
  vm.call_stack.push(CallFrame::{
    return_ip: Some(0),
    locals_base: 0x8000U,
    local_count: 12,
    func_name: "main",
    original_stack_top: 0x100000U,
    caller_line: 0,
    local_buffers: [@bytecode.LocalBuffer::{ offset: 4, size: 8, name: "buf", }],
  })
  vm.load_program(
    code_of([
      instr(PushConst, 0x6000), // src（先压）
      instr(PushConst, 0x8004), // dest（后压=栈顶；span 内）
      instr(CallHost, 31),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 0)
  assert_true(
    vm.error.contains("E3070") || vm.error.contains("栈上缓冲区"),
  )
}

///|
/// 二段锚：义务③（strtol 的 errno 地址从符号表解析——无符号时 None 直通）。
/// strtol("42", NULL, 10) = 42。
test "host2_strtol_basic" {
  let vm = VitroVM::new()
  guard vm.memory.store_u32(vm.mem_map, 0x6000U, 0x00003234U) is Ok(_) else {
    fail("种子 '42'")
  } // 42
  guard vm.memory.store_i8(vm.mem_map, 0x6002U, 0) is Ok(_) else { fail("NUL") }
  vm.load_program(
    code_of([
      instr(PushConst, 10), // base（先压——C 从右往左）
      instr(PushConst, 0), // endptr = NULL
      instr(PushConst, 0x6000), // str（栈顶=首实参）
      instr(CallHost, 117),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 42)
}

///|
/// 二段锚：VFS 族（fopen/fwrite/fclose/fread 全协议 + VFS 状态在 vm）。
test "host2_vfs_family" {
  let vm = VitroVM::new()
  // 写路径串 "f.txt" 与模式 "w" 到堆
  for pair in [("f.txt", 0x6000U), ("w", 0x6010U)] {
    let bytes = @utf8.encode(pair.0)
    for i = 0; i < bytes.length(); i = i + 1 {
      guard vm.memory.store_i8(
          vm.mem_map,
          pair.1 + i.reinterpret_as_uint(),
          bytes[i].to_int(),
        )
        is Ok(_) else {
        fail("路径种子")
      }
    }
    guard vm.memory.store_i8(
        vm.mem_map,
        pair.1 + bytes.length().reinterpret_as_uint(),
        0,
      )
      is Ok(_) else {
      fail("NUL")
    }
  }
  // fopen("f.txt","w") → FILE* 留栈（堆上 4 字节存 fd——FILE* 协议），
  // 续压 nmemb/size/buf 后 fwrite——一次程序完成「开→写」全协议
  for k = 0; k < 3; k = k + 1 {
    guard vm.memory.store_i8(
        vm.mem_map,
        0x7000U + k.reinterpret_as_uint(),
        'x'.to_int(),
      )
      is Ok(_) else {
      fail("x")
    }
  }
  vm.load_program(
    code_of([
      instr(PushConst, 0x6010), // mode（先压——C 从右往左）
      instr(PushConst, 0x6000), // path（栈顶=首实参）
      instr(CallHost, 60), // → FILE* 在栈上（堆地址，read_fd 从中取 fd）
      instr(PushConst, 3), // nmemb
      instr(PushConst, 1), // size
      instr(PushConst, 0x7000), // buf（栈顶=首实参）
      instr(CallHost, 62),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 3) // fwrite 返回写入项数
  assert_eq(vm.error, "")
}

///|
/// 二段锚：va 族三件直通（va_start/va_arg/va_end 协议——最小闭环）。
test "host2_va_family" {
  let vm = VitroVM::new()
  // va_start(last=0x8004, n_fixed=1, n_total=3) → 写 va_list 结构
  vm.load_program(
    code_of([
      instr(PushConst, 3), // n_total（先压）
      instr(PushConst, 1), // n_fixed
      instr(PushConst, 0x8004), // last_param（栈顶=首实参）
      instr(CallHost, 140),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 0) // va_start 返 0（无错误）
  assert_eq(vm.error, "")
} ///|///|///|///|
/// 三段锚：bsearch 命中与未命中（经 call_user_function 比较器）。

///|
test "host3_bsearch_comparator" {
  let vm = VitroVM::new()
  for i = 0; i < 5; i = i + 1 {
    guard vm.memory.store_u32(
        vm.mem_map,
        0x7000U + i.reinterpret_as_uint() * 4U,
        (i + 1).reinterpret_as_uint(),
      )
      is Ok(_) else {
      fail("arr")
    }
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7020U, 4U) is Ok(_) else {
    fail("key4")
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7024U, 99U) is Ok(_) else {
    fail("key99")
  }
  // 比较器注册（ip 10：cmp = *key - *elem；const void* 须解引用）
  assert_true(
    vm.register_function(0, @bytecode.FuncMeta::{
      ip: 10,
      arg_count: 2,
      param_count: 2,
      local_count: 8,
      param_sizes: [1, 1],
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  // **单份 code**：ip 0..9 主流程（两次 bsearch 调用）+ ip 10.. cmp 体
  // （load_program 两次会覆盖 code——call_user_function 的 ip=meta.ip
  // 指向的必须是 cmp 体）
  let code : Array[@opcode.Instruction] = []
  // 第一次：查 4 @0x7020 → 命中 0x700C
  code.push(instr(PushConst, 0))
  code.push(instr(PushConst, 4))
  code.push(instr(PushConst, 5))
  code.push(instr(PushConst, 0x7000))
  code.push(instr(PushConst, 0x7020))
  code.push(instr(CallHost, 81))
  code.push(instr(Ret, 0))
  while code.length() < 10 {
    code.push(instr(Nop, 0))
  }
  // ip 10：cmp 体
  code.push(instr(LoadLocal, 0))
  code.push(instr(LoadMem, 0))
  code.push(instr(LoadLocal, 4))
  code.push(instr(LoadMem, 0))
  code.push(instr(Sub, 0))
  code.push(instr(Ret, 0))
  vm.load_program(code)
  let r = vm.run()
  assert_eq(r, 0x700C)
  assert_eq(vm.error, "")
}

///|
/// 三段锚：printf 全协议（"x=%d!" 单转换符 + 字面量；栈序：参数先压、
/// fmt 后压=栈顶首实参）。
test "host3_printf_protocol" {
  let vm = VitroVM::new()
  let fmt_bytes = @utf8.encode("x=%d!")
  for i = 0; i < fmt_bytes.length(); i = i + 1 {
    guard vm.memory.store_i8(
        vm.mem_map,
        0x6000U + i.reinterpret_as_uint(),
        fmt_bytes[i].to_int(),
      )
      is Ok(_) else {
      fail("fmt")
    }
  }
  guard vm.memory.store_i8(vm.mem_map, 0x6005U, 0) is Ok(_) else { fail("NUL") }
  vm.load_program(
    code_of([
      instr(PushConst, 42), // 实参（先压——C 从右往左）
      instr(PushConst, 0x6000), // fmt（栈顶=首实参）
      instr(CallHost, 15),
    ]),
  )
  let _ = vm.run()
  assert_eq(vm.error, "")
  let outs = vm.output.chunks_of(@host.OutputKind::Stdout)
  assert_eq(outs.length(), 1)
  let text = codes_to_str(outs[0])
  assert_true(
    text.contains("x=42!"),
    msg="输出必须含 x=42!（实得 " + text + "）",
  )
}

///|
/// 三段锚：scanf 全协议（Batch 模式 + %d；成功赋值 1 项、落内存）。
test "host3_scanf_batch_int" {
  let vm = VitroVM::new()
  vm.input = @host.InputState::new([@utf8.encode("42")], true)
  let fmt_bytes = @utf8.encode("%d")
  for i = 0; i < fmt_bytes.length(); i = i + 1 {
    guard vm.memory.store_i8(
        vm.mem_map,
        0x6000U + i.reinterpret_as_uint(),
        fmt_bytes[i].to_int(),
      )
      is Ok(_) else {
      fail("fmt")
    }
  }
  guard vm.memory.store_i8(vm.mem_map, 0x6002U, 0) is Ok(_) else { fail("NUL") }
  vm.load_program(
    code_of([
      instr(PushConst, 0x7000), // ptr（先压）
      instr(PushConst, 0x6000), // fmt（栈顶）
      instr(CallHost, 21),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 1)
  assert_eq(vm.error, "")
  assert_eq(vm.memory.load_u32(vm.mem_map, 0x7000U), Ok(42U))
}

///|
/// 三段锚：getchar Batch 模式 EOF 序列（两字符后 -1 + 粘滞）。
test "host3_getchar_batch_eof" {
  let vm = VitroVM::new()
  vm.input = @host.InputState::new([@utf8.encode("ab")], true)
  let code : Array[@opcode.Instruction] = []
  for k = 0; k < 3; k = k + 1 {
    code.push(instr(CallHost, 33))
  }
  vm.load_program(code)
  let r = vm.run()
  assert_eq(r, -1)
  assert_true(vm.input.eof)
}

///|
/// 三段锚：puts（读串 + 换行 + 返 1）。
test "host3_puts" {
  let vm = VitroVM::new()
  let bytes = @utf8.encode("hi")
  for i = 0; i < bytes.length(); i = i + 1 {
    guard vm.memory.store_i8(
        vm.mem_map,
        0x6000U + i.reinterpret_as_uint(),
        bytes[i].to_int(),
      )
      is Ok(_) else {
      fail("s")
    }
  }
  guard vm.memory.store_i8(vm.mem_map, 0x6002U, 0) is Ok(_) else { fail("NUL") }
  vm.load_program(code_of([instr(PushConst, 0x6000), instr(CallHost, 79)]))
  let r = vm.run()
  assert_eq(r, 1)
  assert_true(
    codes_to_str(vm.output.chunks_of(@host.OutputKind::Stdout)[0]).contains(
      "hi",
    ),
  )
}

///|
/// 三段锚（核心）：call_user_function——比较器用户函数真实执行
/// （cmp(3,1)=2；哨兵帧进 call_stack 后由比较器内 Ret 收尾）。
test "host3_call_user_function" {
  let vm = VitroVM::new()
  assert_true(
    vm.register_function(0, @bytecode.FuncMeta::{
      ip: 10,
      arg_count: 2,
      param_count: 2,
      local_count: 8,
      param_sizes: [1, 1],
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  assert_true(vm.register_function_name(0, "cmp"))
  let code : Array[@opcode.Instruction] = []
  while code.length() < 10 {
    code.push(instr(Nop, 0))
  }
  code.push(instr(LoadLocal, 0)) // 10: a（字节偏移 0）
  code.push(instr(LoadLocal, 4)) // 11: b（字节偏移 4——LoadLocal operand 是字节偏移）
  code.push(instr(Sub, 0)) // 12: a-b
  code.push(instr(Ret, 0))
  vm.load_program(code)
  let result = vm.call_user_function(0, [3, 1], 100)
  guard result is Some(v) else { fail("比较器必须返回") }
  assert_eq(v, 2)
  // 状态恢复：ip/栈/调用栈全回原态
  assert_eq(vm.ip, 0)
  assert_eq(vm.call_stack.length(), 0)
}

///|
/// 三段锚：qsort 默认比较器（字节序）+ 全协议压序。
test "host3_qsort_default_byte_order" {
  let vm = VitroVM::new()
  guard vm.memory.store_i8(vm.mem_map, 0x7000U, 3) is Ok(_) else { fail("b0") }
  guard vm.memory.store_i8(vm.mem_map, 0x7001U, 1) is Ok(_) else { fail("b1") }
  guard vm.memory.store_i8(vm.mem_map, 0x7002U, 2) is Ok(_) else { fail("b2") }
  vm.load_program(
    code_of([
      instr(PushConst, 0), // compar=0（先压——默认字节比较）
      instr(PushConst, 1), // size=1
      instr(PushConst, 3), // nmemb=3
      instr(PushConst, 0x7000), // base（栈顶）
      instr(CallHost, 52),
    ]),
  )
  let _ = vm.run()
  assert_eq(vm.error, "")
  assert_eq(vm.memory.load_i8(vm.mem_map, 0x7000U), Ok(1))
  assert_eq(vm.memory.load_i8(vm.mem_map, 0x7001U), Ok(2))
  assert_eq(vm.memory.load_i8(vm.mem_map, 0x7002U), Ok(3))
}

///|
/// 三段锚：qsort 比较器路径（int 数组升序——经 call_user_function）。
test "host3_qsort_with_comparator" {
  let vm = VitroVM::new()
  guard vm.memory.store_u32(vm.mem_map, 0x7000U, 3U) is Ok(_) else {
    fail("a0")
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7004U, 1U) is Ok(_) else {
    fail("a1")
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7008U, 2U) is Ok(_) else {
    fail("a2")
  }
  assert_true(
    vm.register_function(0, @bytecode.FuncMeta::{
      ip: 10,
      arg_count: 2,
      param_count: 2,
      local_count: 8,
      param_sizes: [1, 1],
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  let code : Array[@opcode.Instruction] = []
  while code.length() < 10 {
    code.push(instr(Nop, 0))
  }
  code.push(instr(LoadLocal, 0))
  code.push(instr(LoadLocal, 1))
  code.push(instr(Sub, 0))
  code.push(instr(Ret, 0))
  vm.load_program(code)
  // 压序：compar → size=4 → nmemb=3 → base（栈顶）
  vm.load_program(
    code_of([
      instr(PushConst, 0), // func idx 0（CallHost operand 是 host id——compar 走地址！）
    ]),
  )
  // compar 是函数指针（Call 用的索引形态在内存里也是 idx）——
  // oracle 里 compar = 函数表索引。压 compar=0（func idx 0）
  vm.stack.clear()
  vm.stack.push(0UL) // compar = func idx 0
  vm.stack.push(4UL) // size=4
  vm.stack.push(3UL) // nmemb=3
  vm.stack.push(0x7000UL) // base
  vm.ip = 0
  vm.error = ""
  vm.load_program(code_of([instr(CallHost, 52)]))
  let _ = vm.run()
  assert_eq(vm.error, "")
  assert_eq(vm.memory.load_u32(vm.mem_map, 0x7000U), Ok(1U))
  assert_eq(vm.memory.load_u32(vm.mem_map, 0x7004U), Ok(2U))
  assert_eq(vm.memory.load_u32(vm.mem_map, 0x7008U), Ok(3U))
}

///|
/// 三段锚：bsearch 命中与未命中（默认字节比较——int LE 升序一致）。
test "host3_bsearch_hit_and_miss" {
  let vm = VitroVM::new()
  for i = 0; i < 5; i = i + 1 {
    guard vm.memory.store_u32(
        vm.mem_map,
        0x7000U + i.reinterpret_as_uint() * 4U,
        (i + 1).reinterpret_as_uint(),
      )
      is Ok(_) else {
      fail("arr")
    }
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7020U, 4U) is Ok(_) else {
    fail("key4")
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7024U, 99U) is Ok(_) else {
    fail("key99")
  }
  // 比较器注册（ip 10：cmp = *key - *elem；const void* 须解引用）
  assert_true(
    vm.register_function(0, @bytecode.FuncMeta::{
      ip: 10,
      arg_count: 2,
      param_count: 2,
      local_count: 8,
      param_sizes: [1, 1],
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  // **单份 code**：ip 0..9 主流程（两次 bsearch 调用）+ ip 10.. cmp 体
  // （load_program 两次会覆盖 code——call_user_function 的 ip=meta.ip
  // 指向的必须是 cmp 体）
  let code : Array[@opcode.Instruction] = []
  // 第一次：查 4 @0x7020 → 命中 0x700C
  code.push(instr(PushConst, 0))
  code.push(instr(PushConst, 4))
  code.push(instr(PushConst, 5))
  code.push(instr(PushConst, 0x7000))
  code.push(instr(PushConst, 0x7020))
  code.push(instr(CallHost, 81))
  code.push(instr(Ret, 0))
  while code.length() < 10 {
    code.push(instr(Nop, 0))
  }
  // ip 10：cmp 体
  code.push(instr(LoadLocal, 0))
  code.push(instr(LoadMem, 0))
  code.push(instr(LoadLocal, 4))
  code.push(instr(LoadMem, 0))
  code.push(instr(Sub, 0))
  code.push(instr(Ret, 0))
  vm.load_program(code)
  let r = vm.run()
  assert_eq(r, 0x700C)
  assert_eq(vm.error, "")
  // 第二次（未命中）：直接换 code 的 key 地址重跑——
  // 主流程改查 99 @0x7024：构造第二份 code（cmp 体 ip 位置不变）
  let code2 : Array[@opcode.Instruction] = []
  code2.push(instr(PushConst, 0))
  code2.push(instr(PushConst, 4))
  code2.push(instr(PushConst, 5))
  code2.push(instr(PushConst, 0x7000))
  code2.push(instr(PushConst, 0x7024))
  code2.push(instr(CallHost, 81))
  code2.push(instr(Ret, 0))
  while code2.length() < 10 {
    code2.push(instr(Nop, 0))
  }
  code2.push(instr(LoadLocal, 0))
  code2.push(instr(LoadMem, 0))
  code2.push(instr(LoadLocal, 4))
  code2.push(instr(LoadMem, 0))
  code2.push(instr(Sub, 0))
  code2.push(instr(Ret, 0))
  vm.load_program(code2)
  vm.ip = 0
  vm.stack.clear()
  vm.error = ""
  let r2 = vm.run()
  assert_eq(r2, 0) // NULL
}

///|
/// 三段锚：U2#13 参数形状教学诊断（qsort 传 8 字节参数比较器 → trap）。
test "host3_qsort_param_shape_diag" {
  let vm = VitroVM::new()
  assert_true(
    vm.register_function(0, @bytecode.FuncMeta::{
      ip: 10,
      arg_count: 2,
      param_count: 2,
      local_count: 16,
      param_sizes: [2, 2], // 8 字节参数——违约形状
      return_type: @ast.Type::Int(false, false),
      param_types: [],
      is_variadic: false,
      local_buffers: [],
    }),
  )
  let result = vm.call_user_function(0, [0x7000, 0x7004], 100)
  assert_true(result is None)
  assert_true(
    vm.error.contains("比较函数的参数必须是 4 字节指针"),
  )
}

///|
/// 三段锚：STEP（current_line 更新）+ guards 死面直通。
test "host3_step_and_guards" {
  let vm = VitroVM::new()
  vm.load_program(
    code_of([
      instr(PushConst, 77),
      instr(CallHost, 1), // STEP
      instr(PushConst, 0x5000),
      instr(CallHost, 131), // set_array_guard（死面直通）
      instr(CallHost, 132), // clear_array_guard
    ]),
  )
  let _ = vm.run()
  assert_eq(vm.current_line, 77)
  assert_eq(vm.error, "")
}

///|
/// 六轮审阅 P2 锚：bsearch 野指针 key（U2#13——key+size 越界按未找到
/// 返回 NULL，不进比较器；且早退不减深度）。
test "host3_bsearch_wild_key_null" {
  let vm = VitroVM::new()
  for i = 0; i < 5; i = i + 1 {
    guard vm.memory.store_u32(
        vm.mem_map,
        0x7000U + i.reinterpret_as_uint() * 4U,
        (i + 1).reinterpret_as_uint(),
      )
      is Ok(_) else {
      fail("arr")
    }
  }
  // key = 0xFFFFF0（+4 越过 MEM_SIZE）——野指针
  vm.load_program(
    code_of([
      instr(PushConst, 0), // compar
      instr(PushConst, 4),
      instr(PushConst, 5),
      instr(PushConst, 0x7000),
      instr(PushConst, 0xFFFFF0),
      instr(CallHost, 81),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 0) // NULL（不 trap、不进比较器）
  assert_eq(vm.error, "")
  assert_eq(vm.qsort_depth, 0) // 早退不减深度——计数器未被污染
}

///|
/// 六轮审阅 P2 锚：bsearch 默认字节比较分支（compar=0 不查函数表——
/// 未注册任何函数时字节比较命中）。
test "host3_bsearch_default_branch" {
  let vm = VitroVM::new()
  for i = 0; i < 5; i = i + 1 {
    guard vm.memory.store_u32(
        vm.mem_map,
        0x7000U + i.reinterpret_as_uint() * 4U,
        (i + 1).reinterpret_as_uint(),
      )
      is Ok(_) else {
      fail("arr")
    }
  }
  guard vm.memory.store_u32(vm.mem_map, 0x7020U, 3U) is Ok(_) else {
    fail("key3")
  }
  vm.load_program(
    code_of([
      instr(PushConst, 0), // compar=0 → 默认字节比较（未注册函数也工作）
      instr(PushConst, 4),
      instr(PushConst, 5),
      instr(PushConst, 0x7000),
      instr(PushConst, 0x7020),
      instr(CallHost, 81),
    ]),
  )
  let r = vm.run()
  assert_eq(r, 0x7008) // 3 在 idx2 → base+8
  assert_eq(vm.error, "")
}

///|
/// 六轮审阅 P2 锚：qsort/bsearch 深度限 8（共用计数器——8 层后 note+NULL）。
test "host3_depth_limit_8" {
  let vm = VitroVM::new()
  vm.qsort_depth = 8 // 直接置满
  guard vm.memory.store_u32(vm.mem_map, 0x7020U, 4U) is Ok(_) else {
    fail("key")
  }
  vm.load_program(
    code_of([
      instr(PushConst, 0),
      instr(PushConst, 4),
      instr(PushConst, 5),
      instr(PushConst, 0x7000),
      instr(PushConst, 0x7020),
      instr(CallHost, 81), // bsearch @深度 8 → note + NULL
    ]),
  )
  let r = vm.run()
  assert_eq(r, 0)
  assert_true(vm.output.chunks_of(@host.OutputKind::Note).length() >= 1)
  vm.qsort_depth = 8
  vm.stack.clear()
  vm.ip = 0
  vm.error = ""
  vm.load_program(
    code_of([
      instr(PushConst, 0),
      instr(PushConst, 1),
      instr(PushConst, 2),
      instr(PushConst, 0x7000),
      instr(CallHost, 52), // qsort @深度 8 → note + no-op
    ]),
  )
  let _ = vm.run()
  assert_true(vm.output.chunks_of(@host.OutputKind::Note).length() >= 2)
}

///|
/// 病 10 锚（#47，2026-10-09）：指针路径越界文案（format_bounds_error）
/// **不得内嵌 [location] 段**——location 统一由 trap() 追加（带列）；
/// 内嵌段曾致一条诊断出现两个 [location]（一个无列一个有列），违反
/// trap.mbt 头注的「渲染单点纪律」。下标路径（exec_debug TrapBounds 臂）
/// 本就不内嵌，本锚锁指针路径对齐。
test "bounds_message_no_embedded_location" {
  let vm = VitroVM::new()
  vm.set_symbols([
    @bytecode.Symbol::{
      name: "a",
      addr: 4U,
      is_local: true,
      ty: @ast.Type::Array(@ast.Type::Int(false, false), 4, [], false, false, []),
      scope_depth: 0,
      func_name: "main",
      decl_line: 1,
    },
  ])
  vm.call_stack.push(CallFrame::{
    return_ip: Some(0),
    locals_base: 0x8000U,
    local_count: 1,
    func_name: "main",
    original_stack_top: 0U,
    caller_line: 0,
    local_buffers: [],
  })
  // local 数组实际基址 = locals_base(0x8000) + sym.addr(4) = 0x8004；
  // 取 a[4] 元素地址（基址+16，越界一格）——命中 Some 臂尾部宽容窗
  let (s, s_code) = vm.format_bounds_error(0x8018U)
  assert_eq(s_code, "E3086", msg="#261 数组命中带码")
  assert_true(
    s.contains("数组越界"),
    msg="锚有效性：须命中 Some 臂（符号扫描成功）",
  )
  assert_false(
    s.contains("[location]"),
    msg="文案内不得内嵌 location 段",
  )
}

///|
/// trap 文案资产漂移锁（#60 批二，2026-10-10）：div_zero/inf_loop 无变量
/// 场景的逐字节输出——改资产模板（E3088_div_zero/E_inf_loop）即红（模板的
/// golden 面；有变量段的等价由既有锚 + 契约锚覆盖）。#261（2026-10-24）：
/// div_zero 立码 E3088，文案首段带码。
test "trap_asset_template_drift_lock" {
  let vm = VitroVM::new()
  let div = vm.format_div_zero_error(10)
  assert_eq(
    div, "[divide-zero] 除零错误 (E3088)：你试图用 10 除以 0。\n\n[cause] 原因：除数不能为 0。\n[fix] 检查你的除法表达式，确保除数在被除之前不是 0。\n[note] 示例：如果变量 b 可能为 0，先用 if 判断：\n    if (b != 0) {\n        result = a / b;\n    }",
  )
  let loop_msg = vm.format_infinite_loop_error()
  // #133 止血包翻新（2026-10-16）：资源墙/死循环分家——指引先分辨两种
  // 可能（提预算命令给全），死循环退为次因
  assert_eq(
    loop_msg, "[step-limit] 程序执行步数达到预算上限（10000000 步）被安全截断——这是资源墙，不一定是你程序的错误。\n\n[cause] 两种可能，先分辨你是哪种：\n  • 计算量确实大（大循环/大搜索的合法负载——算法作业常见）：预算不够，不是 bug。提高预算再跑：serve/api 用 config.set（preset:\"algo\" 一键到 20 亿步，或 max_steps 单调），CLI 用 run --max-steps N\n  • 真无限循环（预算怎么加都不够）：循环条件永远为真（如 while(1)）、循环变量没有更新（如忘了写 i++）、递归函数没有终止条件\n[fix] 先加预算重跑一次：跑完了就是计算量问题；同样位置再撞墙，检查循环体中是否有改变循环条件的语句。",
  )
}

///|
/// #61 第一梯队（2026-10-11）：U 系对偶段（opcode 138..150）执行语义
/// 值锚——病 31~34 的直驱锁（CastU2Q/U2D/U2F 零符号位、Trunc 窄化、
/// Q 族无符号除/模/取反/比较）；LoadMemUByte 的内存面由 e2e 语料锚
/// （memset 0xAB 读 0xAB）承接不在此直驱。改判据此锚红。
test "exec_u_series_duality_issue61" {
  // CastU2Q：u32 位 0xFFFFFFFF 零扩展 → 4294967295L（病 31：(long long)4294967295u）
  let vm = VitroVM::new()
  vm.load_program(code_of([instr(PushConst, -1), instr(CastU2Q, 0)]))
  ignore(vm.step())
  ignore(vm.step())
  assert_eq(vm.stack[vm.stack.length() - 1].reinterpret_as_int64(), 4294967295L)
  // CastU2D：u32 位 0xEE6B2800（3000000000u）→ 3000000000.0 而非负值
  let vm2 = VitroVM::new()
  vm2.load_program(code_of([instr(PushConst, -1294967296), instr(CastU2D, 0)]))
  ignore(vm2.step())
  ignore(vm2.step())
  assert_eq(
    vm2.stack[vm2.stack.length() - 1].reinterpret_as_double(),
    3000000000.0,
  )
  // CastU2F：4294967295u → f32 最近可表示 4294967296.0（24 位尾数舍入）
  let vm3 = VitroVM::new()
  vm3.load_program(code_of([instr(PushConst, -1), instr(CastU2F, 0)]))
  ignore(vm3.step())
  ignore(vm3.step())
  assert_eq(
    Float::reinterpret_from_uint(vm3.stack[vm3.stack.length() - 1].to_uint()),
    Float::from_double(4294967296.0),
  )
  // TruncByte：200 → -56（病 33：char c=200）
  let vm4 = VitroVM::new()
  vm4.load_program(code_of([instr(PushConst, 200), instr(TruncByte, 0)]))
  ignore(vm4.step())
  ignore(vm4.step())
  assert_eq(vm4.stack[vm4.stack.length() - 1].to_int(), -56)
  // TruncUByte：300 → 44（unsigned char uc=300）
  let vm5 = VitroVM::new()
  vm5.load_program(code_of([instr(PushConst, 300), instr(TruncUByte, 0)]))
  ignore(vm5.step())
  ignore(vm5.step())
  assert_eq(vm5.stack[vm5.stack.length() - 1].to_int(), 44)
}

///|
/// #61 第一梯队：Q 族无符号四则/比较值锚（2^64-1 域——signed DivQ 会
/// 把 -1 位当负数；病 34 的 d/3、d%7、d>3 三形态）。
test "exec_q_unsigned_ops_issue61" {
  let max_u64 : Int64 = -1L // 位模式 0xFFFFFFFFFFFFFFFF
  // UDivQ / UModQ：(2^64-1)/3、(2^64-1)%7
  let vm = VitroVM::new()
  vm.set_i64_constants([max_u64, 3L, 7L])
  vm.load_program(
    code_of([
      instr(PushConstQ, 0),
      instr(PushConstQ, 1),
      instr(UDivQ, 0),
      instr(PushConstQ, 0),
      instr(PushConstQ, 2),
      instr(UModQ, 0),
    ]),
  )
  for _i in 0..<6 {
    ignore(vm.step())
  }
  assert_eq(
    vm.stack[vm.stack.length() - 2].reinterpret_as_int64(),
    6148914691236517205L,
  )
  assert_eq(vm.stack[vm.stack.length() - 1].reinterpret_as_int64(), 1L)
  // UNegQ：模 2^64 补码（-1 → 1L；对照 NegQ 的 LLONG_MIN trap 不触发）
  let vm2 = VitroVM::new()
  vm2.set_i64_constants([max_u64])
  vm2.load_program(code_of([instr(PushConstQ, 0), instr(UNegQ, 0)]))
  ignore(vm2.step())
  ignore(vm2.step())
  assert_eq(vm2.stack[vm2.stack.length() - 1].reinterpret_as_int64(), 1L)
  // ULtQ/UGeQ：2^63 位（signed 负数）在无符号域 > 1（病 34：a>0 得 0 的根）
  let vm3 = VitroVM::new()
  vm3.set_i64_constants([-9223372036854775808L, 1L]) // 2^63 位模式
  vm3.load_program(
    code_of([
      instr(PushConstQ, 0),
      instr(PushConstQ, 1),
      instr(UGtQ, 0),
      instr(PushConstQ, 0),
      instr(PushConstQ, 1),
      instr(ULeQ, 0),
    ]),
  )
  for _i in 0..<6 {
    ignore(vm3.step())
  }
  assert_eq(vm3.stack[vm3.stack.length() - 2].to_int(), 1)
  assert_eq(vm3.stack[vm3.stack.length() - 1].to_int(), 0)
}

///|
/// #61 第一梯队：UDivQ 除零文案 u64 版——被除数无符号渲染（4000000000
/// 不得渲染成负数——病 93 同族预防锚）。
test "exec_udivq_zero_diag_unsigned_render" {
  let vm = VitroVM::new()
  vm.set_i64_constants([4000000000L, 0L])
  vm.load_program(
    code_of([instr(PushConstQ, 0), instr(PushConstQ, 1), instr(UDivQ, 0)]),
  )
  ignore(vm.step())
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Trap)
  assert_true(vm.error.contains("4000000000"))
  assert_false(vm.error.contains("-294967296"))
}

///|
/// #163（2026-10-21，C11 Annex F / IEC 60559）：浮点除零走 IEEE 语义
/// （±inf / NaN）不再 trap——整数除零 trap 是受检设计（int 域 UB 面），
/// 浮点域 Annex F 下 1.0/0.0=+inf 是**定义行为**（clang/gcc 默认）；
/// 旧 DivF/DivD 显式 trap 系迁移期照搬 oracle（头注在案），oracle
/// 退役后该语义失去锚，按 clang 真值收编。红锚：修复前 r is Trap。
test "exec_float_div_zero_ieee_issue163" {
  // 1.0 / 0.0 = +inf（位模式 0x7FF0000000000000）
  let vm = VitroVM::new()
  vm.load_program(
    code_of([instr(PushConstD, 1), instr(PushConstD, 0), instr(DivD, 0)]),
  )
  vm.set_f64_constants([0.0, 1.0])
  ignore(vm.step())
  ignore(vm.step())
  let r = vm.step()
  assert_true(r is Ok, msg="1.0/0.0 不得 Trap（Annex F = +inf）")
  match vm.stack.length() {
    1 =>
      assert_eq(
        vm.stack[0],
        9218868437227405312UL,
        msg="应压 +inf 位模式 0x7FF0000000000000",
      )
    _ => fail("栈形态坏")
  }
  // 0.0 / 0.0 = NaN（指域非零）
  let vm2 = VitroVM::new()
  vm2.load_program(
    code_of([instr(PushConstD, 0), instr(PushConstD, 0), instr(DivD, 0)]),
  )
  vm2.set_f64_constants([0.0])
  ignore(vm2.step())
  ignore(vm2.step())
  let r2 = vm2.step()
  assert_true(r2 is Ok, msg="0.0/0.0 不得 Trap（Annex F = NaN）")
  let bits = vm2.stack[0]
  let exp_bits = bits & 0x7FF0000000000000UL
  assert_eq(
    exp_bits,
    0x7FF0000000000000UL,
    msg="NaN 指数域应全 1（实得 0x\{bits.reinterpret_as_int64().to_string()}）",
  )
  // -1.0 / 0.0 = -inf（符号位）
  let vm3 = VitroVM::new()
  vm3.load_program(
    code_of([instr(PushConstD, 1), instr(PushConstD, 0), instr(DivD, 0)]),
  )
  vm3.set_f64_constants([0.0, -1.0])
  ignore(vm3.step())
  ignore(vm3.step())
  let r3 = vm3.step()
  assert_true(r3 is Ok, msg="-1.0/0.0 不得 Trap（= -inf）")
  assert_eq(vm3.stack[0], 18442240474082181120UL, msg="应压 -inf 位模式")
}

///|
/// #314（2026-10-26）：步数超限 trap 的 stale/changed 分组。病灶 =
/// step() 里快照刷新先于超限判定，max_steps 为 SNAPSHOT_INTERVAL
/// (100000) 整数倍时（默认 10^7 = ×100 必中），超限那一步恰先刷快照
/// ⇒ 比较时快照已等于当前值 ⇒ 恒全 stale「没有变化的变量」（i 每步
/// 自增也被判没变，与 [cause] 文案自相矛盾）。修复 = 超限判定先于
/// 刷新（trap 出口不刷——刷了也不会被消费）。
/// 三锚：① 倍数 max_steps=200000 分组须为 changed（修复前红——J9
/// 证红现场）；② 非倍数 250000 现状已对，锁防回归；③ 最小倍数
/// 100000（快照从未建立）无分组段——诚实的「无法判定」而非误判。
test "exec_inf_loop_snapshot_stale_changed_issue314" {
  // 全局 i 无限自增循环（每轮 6 步：读 i / 推 1 / 加 / 写 i / 推真 / 跳回 ip0）
  fn loop_vm(max_steps : Int32) -> VitroVM {
    let vm = VitroVM::new()
    vm.set_symbols([
      @bytecode.Symbol::{
        name: "i",
        addr: @bytecode.GLOBAL_START,
        is_local: false,
        ty: @ast.Type::Int(false, false),
        scope_depth: 0,
        func_name: "main",
        decl_line: 1,
      },
    ])
    vm.set_max_steps(max_steps)
    vm.load_program(
      code_of([
        instr(LoadGlobal, 0),
        instr(PushConst, 1),
        instr(Add, 0),
        instr(StoreGlobal, 0),
        instr(PushConst, 1),
        instr(JumpIfNotZero, 0),
      ]),
    )
    vm
  }
  // ① 倍数形态（=2×SNAPSHOT_INTERVAL）：修复前第 200000 步先刷快照
  // 再比较 → i 判 stale「没有变化的变量」；修复后快照停留在第
  // 100000 步（间隔恰 100000，与文案口径一致）→ changed
  let vm = loop_vm(200000)
  ignore(vm.run())
  assert_true(
    vm.error.contains("发生变化的变量"),
    msg="倍数 max_steps 下每步自增的 i 须判 changed（修复前恒全 stale）",
  )
  assert_false(
    vm.error.contains("没有变化的变量"),
    msg="倍数 max_steps 下不得把变化中的 i 误判为 stale",
  )
  // ② 非倍数形态 250000：现状即对（快照来自第 200000 步）——交换判定
  // 顺序不得改坏此侧
  let vm2 = loop_vm(250000)
  ignore(vm2.run())
  assert_true(
    vm2.error.contains("发生变化的变量"),
    msg="非倍数 max_steps 分组回归锚（现状已对）",
  )
  // ③ 最小倍数 100000：快照从未建立 → 两段皆空（无分组段），不得
  // 出现「没有变化的变量」误判
  let vm3 = loop_vm(100000)
  ignore(vm3.run())
  assert_false(
    vm3.error.contains("没有变化的变量"),
    msg="快照未建立时不得伪造 stale 分组",
  )
}

///|
/// #471（2026-11-05）：CastD2UQ 直驱锚——f64→u64 饱和无符号转换。
/// 域内 [0,2^64) 无损（含 [2^63,2^64) 段——1.8e19 修前经 CastD2Q 饱和
/// INT64_MAX 即病灶）；负值→0；≥2^64→UINT64_MAX。
test "exec_cast_d2uq_domain_and_saturate" {
  // 0.5 → 0（向零截断）
  let vm = VitroVM::new()
  vm.f64_constants.push(0.5)
  vm.load_program(code_of([instr(PushConstD, 0), instr(CastD2UQ, 0)]))
  let _ = vm.run()
  assert_true(vm.error.is_empty())
  assert_eq(vm.pop(), 0UL)
  // 18000000000000000000.0（≥2^63 域内段）→ 位同值
  let vm2 = VitroVM::new()
  vm2.f64_constants.push(18000000000000000000.0)
  vm2.load_program(code_of([instr(PushConstD, 0), instr(CastD2UQ, 0)]))
  let _ = vm2.run()
  assert_true(vm2.error.is_empty())
  assert_eq(vm2.pop(), 18000000000000000000UL)
  // -1.5 → 0（负饱和）
  let vm3 = VitroVM::new()
  vm3.f64_constants.push(-1.5)
  vm3.load_program(code_of([instr(PushConstD, 0), instr(CastD2UQ, 0)]))
  let _ = vm3.run()
  assert_true(vm3.error.is_empty())
  assert_eq(vm3.pop(), 0UL)
}
