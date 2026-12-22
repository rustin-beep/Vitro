// 蓝本注记：文内 Rust 源引用（`*.rs` 路径/行号/符号）均为档案态蓝本——tag rust-oracle-freeze（2026-10-05 删区），现为本仓自主基线。

///|
/// 函数体检查（照搬 Rust `decl.rs` 的 visit_func_decl/dispatch_stmt/
/// check_user_func 族 + `decl_types.rs` 的 auto/typeof 推导 + `cpp_auto.rs`
/// deduce_auto_type 的 **C 子集** + `convert.rs` 的
/// expr_involves_array_or_pointer）。**函数式重建**：Stmt/FuncDecl 值进
/// 值出（VarDecl 的类型替换与数组尺寸推断经返回值回传，E4 面对齐）。
///
/// C++ 分支剔除登记（C AST 不产对应节点/条件恒 false，分支不命中即
/// 等价；S9 C++ 片随批补）：try_process_ctor_init 全函数（`__ctor__` 名
/// 与 is_class() 判据 C 恒 false——VarDecl 巨臂的 is_ctor_init 恒 false，
/// declare_var 因此恒在 init 处理后执行）；resolve_template_id；
/// check_user_func 第三级模板隐式实例化；deduce_auto_type 的 New/Lambda/
/// MemberCall 臂；visit_func_decl_with_fields（类字段预注册版本）；
/// evaluate_constexpr（非类型模板参数求值）；check_and_adjust_call_args
/// 的引用绑定段（Reference 形参 C 不产）。VarDecl 巨臂的 Call-init 分支
/// 与 else 分支对 C 面等价（唯一差异 `__ctor__ && is_class` 恒
/// false）——合并为单一 else 路径。

///|
/// 函数声明检查：形参登记 + 函数体 dispatch + goto/label 闭合检查。
/// 返回改写后的 FuncDecl（body 内 lowering 回传）。
fn TypeChecker::visit_func_decl(
  self : TypeChecker,
  node : @ast.FuncDecl,
) -> @ast.FuncDecl {
  self.current_file = node.source_file
  self.current_func_return = Some(node.return_type)
  self.current_func_params.clear()
  self.func_labels.clear()
  self.pending_gotos.clear()
  // #145 对抗补面（2026-10-18，clang 三面同口径）：**定义**（非原型）
  // 的形参值类型与返回值类型须完整——原型（body None）允许不完整
  //（C11 §6.7.6.3p12 参数不完整合法，定义处 clang 报 variable has
  // incomplete type / incomplete result type）
  if node.body is Some(_) {
    for p in node.params {
      // #182 D-1：void_ok 豁免 f(void) 无名形态（有名 void x 罕见形态
      // 随此豁免，登记边界——不误伤优先）
      self.check_type_complete(p.ty, p.loc, void_ok=true)
    }
    self.check_type_complete(node.return_type, node.loc, void_ok=true)
  }
  self.enter_scope()
  for p in node.params {
    self.current_func_params.insert(p.name)
    // M09-C2（#433 批 B9 三批，2026-11-12）：补 loc~——修前缺省落
    // SourceLoc(0,0)，`void f(int x){ int x=200; }` 的 E3001 报 0:0
    //（clang 给 1:21 精确位置）
    self.declare_var(
      p.name,
      p.ty,
      is_global=false,
      is_extern=false,
      is_static=false,
      loc=p.loc,
    )
  }
  let new_body : @ast.Stmt? = match node.body {
    // #138（2026-10-17）：参数作用域 = 函数体（C11 §6.2.1p4，clang
    // redefinition 口径）——函数体最外层 block 不再另开 scope，其声明
    // 与参数同层：`void f(int x) { int x = 200; }` 旧两 scope 分层致
    // declare_var 的 E3001 检查扑空零诊断（误收，LLM 语料批三模型命中
    // clang 均 error）；内层 block shadowing 照旧合法（clang 同）。
    // 非 block 函数体 C 语法不产，兜底照旧 dispatch。
    Some(Block(stmts, bloc)) => {
      for i in 0..<stmts.length() {
        stmts[i] = self.dispatch_stmt(stmts[i])
      }
      Some(Block(stmts, bloc))
    }
    Some(other) => Some(self.dispatch_stmt(other))
    None => None
  }
  let unresolved : Array[(String, @source.SourceLoc)] = []
  for pair in self.pending_gotos {
    if !self.func_labels.contains(pair.0) {
      unresolved.push(pair)
    }
  }
  for pair in unresolved {
    self.report_error(
      "goto 目标标签 '\{pair.0}' 未定义",
      pair.1,
      E3071_UndefinedLabel,
    )
  }
  self.pending_gotos.clear()
  self.func_labels.clear()
  self.exit_scope()
  self.current_func_params.clear()
  // #517 P3-14（C7）：未初始化局部标量读取的静态警告（保守数据流——
  // W3099；挂点与 W3084 同点：函数体定型尾段；参数名集传入 = KNR
  // 参数声明不追踪的 CI 连坐修正）
  if node.body is Some(body_stmt2) {
    let pnames : Array[String] = []
    for p in node.params {
      pnames.push(p.name)
    }
    self.check_uninitialized_reads(node.name, pnames, body_stmt2)
  }
  // #214（2026-10-22）：非 void 函数的未返回路径教学警告——所有出口
  // 路径缺 return 时返回值未定义（C 标准不保证任何值，得 0 只是巧合）；
  // clang -Wreturn-type 同点。always_returns 判据对齐 clang 矩阵
  //（审阅 P1-1 批 2026-10-23 补全四形态）：Return/Block 尾段/if-else
  // 双臂/while(true)/for(;;)/do-while 体必返/switch 全 case 臂+default
  // 必返；main 豁免（C11 5.1.2.2.3 隐式 return 0——clang 同判不告警）
  if node.body is Some(body_stmt) &&
    !(node.return_type.kind() is TK_Void) &&
    node.name != "main" {
    if !always_returns(body_stmt) {
      self.report_warning(
        "非 void 函数 '\{node.name}' 存在未返回路径——返回值将是未定义值，每条出口路径都需要 return",
        node.loc,
        W3084_MissingReturnPath,
      )
    }
  }
  { ..node, body: new_body, }
}

///|
/// 语句是否必然产生 return（#214 缺 return 检测的控制流近似；判据对齐
/// clang -Wreturn-type 矩阵——审阅 P1-1 批 2026-10-23）：Return 直判；
/// Block 任一尾部子语句命中即整体必然（顺序语句只有最后能到）；if 带
/// else 且双臂必然则必然；while(true)/for(;;) 无 break 直判；do-while
/// 体必返则必返（体至少执行一次，与 cond 无关）；switch 全 case 臂
/// 必返且 default 在场（缺 default 有贯穿出口——clang 同判告警）。
fn always_returns(stmt : @ast.Stmt) -> Bool {
  match stmt {
    Return(_, _) => true
    Block(stmts, _) => {
      let mut hit = false
      for s in stmts {
        if always_returns(s) {
          hit = true
          break
        }
      }
      hit
    }
    If(_, then_s, else_s, _) =>
      match else_s {
        Some(e) => always_returns(then_s) && always_returns(e)
        None => false
      }
    While(cond, _, _) =>
      match cond {
        Literal(v, _, _) => v != 0 && !stmt_contains_break(stmt)
        _ => false
      }
    For(_, cond, _, _, _) =>
      match cond {
        None => !stmt_contains_break(stmt)
        Some(Literal(v, _, _)) => v != 0 && !stmt_contains_break(stmt)
        _ => false
      }
    DoWhile(body, _, _) => always_returns(body)
    Switch(_, body, _) => switch_all_cases_return(body)
    Label(_, inner, _) => always_returns(inner)
    _ => false
  }
}

///|
/// switch 体（Block 或裸 Case 链）是否「全 case 臂必返且 default 在场」。
fn switch_all_cases_return(body : @ast.Stmt) -> Bool {
  let cases : Array[@ast.Stmt] = match body {
    Block(stmts, _) => stmts
    other => [other]
  }
  let mut has_default = false
  let mut seen_case = false
  for c in cases {
    match c {
      Case(None, inner, _) => {
        has_default = true
        if !always_returns(inner) {
          return false
        }
      }
      Case(Some(_), inner, _) => {
        seen_case = true
        if !always_returns(inner) {
          return false
        }
      }
      _ => ()
    }
  }
  seen_case && has_default
}

///|
/// 语句树内是否含 break（while(true){...break...} 的返回必然性撤销）。
fn stmt_contains_break(stmt : @ast.Stmt) -> Bool {
  match stmt {
    // M09-A3 处方（2026-11-02，#433）：顶层传入的是循环节点本身——剥一层
    // 进 body，用「不下钻嵌套循环」扫描。旧实现无条件下钻：内层循环的
    // break 被算到外层（`while(1){while(c)break;}` 外层永不落尾却判
    // 「含 break」⇒ W3084 假阳性，clang/gcc -Wall -Wextra 零警）。
    While(_, body, _) => body_has_own_break(body)
    DoWhile(body, _, _) => body_has_own_break(body)
    For(_, _, _, body, _) => body_has_own_break(body)
    Switch(_, body, _) => body_has_own_break(body)
    other => body_has_own_break(other)
  }
}

///|
/// M09-A3 处方：循环体**自身**的 break（不下钻嵌套 While/DoWhile/For/
/// Switch——其 break 属内层；Block 顺序扫描遇 Return 即停——其后不可达，
/// `while(1){return 1;break;}` 不再假警）。已知权衡：嵌套循环体内含
/// switch 内 break 的混合形态保守侧判（宁可多警不漏警）。
fn body_has_own_break(stmt : @ast.Stmt) -> Bool {
  match stmt {
    Break(_) => true
    Block(stmts, _) => {
      for s in stmts {
        if s is Return(_, _) {
          return false
        }
        if body_has_own_break(s) {
          return true
        }
      }
      false
    }
    If(_, t, e, _) => {
      let tb = body_has_own_break(t)
      let eb = match e {
        Some(x) => body_has_own_break(x)
        None => false
      }
      tb || eb
    }
    While(_, _, _) | DoWhile(_, _, _) | For(_, _, _, _, _) | Switch(_, _, _) =>
      false
    Case(_, inner, _) => body_has_own_break(inner)
    Label(_, inner, _) => body_has_own_break(inner)
    _ => false
  }
}

///|
/// 语句分派（C 子集 14 变体；RangeFor 为 C++ 剔除登记直通，Try 照搬
/// E4001 拒绝——reserved-for-csharp，C 解析路径不产）。
fn TypeChecker::dispatch_stmt(
  self : TypeChecker,
  stmt : @ast.Stmt,
) -> @ast.Stmt {
  match stmt {
    Block(stmts, loc) => {
      self.enter_scope()
      for i in 0..<stmts.length() {
        stmts[i] = self.dispatch_stmt(stmts[i])
      }
      self.exit_scope()
      Block(stmts, loc)
    }
    VarDecl(var_type, name, init, extra_vars, is_static, is_register, loc) => {
      let (new_ty, new_init) = self.process_var_decl(
        var_type,
        name,
        init,
        loc,
        is_static~,
        is_register~,
      )
      // extra_vars 逐个处理（同主路径）；#156：extra 同属一句声明，
      // register 存储类随整句。M09-A1 处方（2026-11-02，#433）：static
      // 同轨——C11 §6.7.1 存储类说明符作用于**整条声明**（extra 同为
      // static；旧 is_static=false 系 Rust 无源同形照搬：`static int
      // x=1, y=n;` 旧零诊断误收 + 静默置 0，clang 三方 error）。
      let processed_extras : Array[@ast.VarDeclExtra] = []
      for extra in extra_vars {
        let (ety, einit) = self.process_var_decl(
          extra.var_type,
          extra.name,
          extra.init,
          loc,
          is_static~,
          is_register~,
        )
        processed_extras.push({ var_type: ety, name: extra.name, init: einit, })
      }
      VarDecl(
        new_ty, name, new_init, processed_extras, is_static, is_register, loc,
      )
    }
    Expr(expr, loc) => {
      let (_, new_expr) = self.resolve_expr_type(expr)
      Expr(new_expr, loc)
    }
    If(cond, then_stmt, else_stmt, loc) => {
      let new_cond = self.check_condition(cond, "if 条件", loc)
      let new_then = self.dispatch_stmt(then_stmt)
      let new_else = match else_stmt {
        Some(e) => Some(self.dispatch_stmt(e))
        None => None
      }
      If(new_cond, new_then, new_else, loc)
    }
    While(cond, body, loc) => {
      let new_cond = self.check_condition(cond, "while 条件", loc)
      self.loop_depth += 1
      let new_body = self.dispatch_stmt(body)
      self.loop_depth -= 1
      While(new_cond, new_body, loc)
    }
    DoWhile(body, cond, loc) => {
      self.loop_depth += 1
      let new_body = self.dispatch_stmt(body)
      self.loop_depth -= 1
      let new_cond = self.check_condition(cond, "do...while 条件", loc)
      DoWhile(new_body, new_cond, loc)
    }
    For(init, cond, step, body, loc) => {
      self.enter_scope()
      let new_init : @ast.Stmt? = match init {
        Some(i) => Some(self.dispatch_stmt(i))
        None => None
      }
      let new_cond : @ast.Expr? = match cond {
        Some(c) => {
          let nc = self.check_condition(c, "for 条件", loc)
          // 病 19（#61，2026-10-10）：for 条件 Le + 数组/指针参与的
          // off-by-one **教学提示**转 H 级（Clang 默认无对应警告——#50 拍板
          // 转 H 教学层）；静态可判定的常数下标越界仍由 W3051 承载
          //（expr.mbt resolve_index，-Warray-bounds 对齐）。
          match nc {
            Binary(Le, left, right, _, _) =>
              if self.expr_involves_array_or_pointer(left) ||
                self.expr_involves_array_or_pointer(right) {
                self.report_hint(
                  "循环条件中使用了 '<='，如果用于数组索引，可能导致越界（off-by-one 错误）。你是否想使用 '<'？",
                  loc,
                  H3069_LoopLeOffByOneHint,
                )
              }
            _ => ()
          }
          Some(nc)
        }
        None => None
      }
      for i in 0..<step.length() {
        let (_, s) = self.resolve_expr_type(step[i])
        step[i] = s
      }
      self.loop_depth += 1
      let new_body = self.dispatch_stmt(body)
      self.loop_depth -= 1
      self.exit_scope()
      For(new_init, new_cond, step, new_body, loc)
    }
    Return(value, loc) => {
      // current_func_return 在 visit_func_decl 必先设值（None 不可达，
      // 兜底按非 void 处理）
      let is_void = match self.current_func_return {
        Some(t) => t.kind() is TK_Void
        None => false
      }
      let new_value : @ast.Expr? = if is_void {
        if value is Some(_) {
          self.report_error(
            "void 函数不能有返回值",
            loc,
            E3012_VoidFuncReturnValue,
          )
        }
        value
      } else {
        match value {
          Some(v) => {
            let (val_type, new_v) = self.resolve_expr_type(v)
            let expected = match self.current_func_return {
              Some(t) => t
              None => @ast.Type::int()
            }
            // #56 补丁（#50 批②语料翻面时实锤）：return 语句的值检查传
            // 表达式句柄——`return NULL`（返回指针函数）是高频惯用法，
            // 原漏传致 NULL 被抹成 Int 后误报 W3054（13 调用点之外的第
            // 14 处）
            if !self.check_assignable(expected, val_type, loc, value_expr=new_v) {
              let shown = match self.current_func_return {
                Some(t) => t.to_c_string()
                None => "int"
              }
              self.report_error(
                "返回类型不匹配：期望 '\{shown}'，实际 '\{val_type.to_c_string()}'",
                loc,
                E3014_ReturnTypeMismatch,
              )
              Some(new_v)
            } else {
              Some(insert_implicit_cast(new_v, expected))
            }
          }
          None => {
            self.report_error(
              "非 void 函数必须返回一个值",
              loc,
              E3013_MissingReturnValue,
            )
            None
          }
        }
      }
      Return(new_value, loc)
    }
    Break(loc) => {
      if self.loop_depth <= 0 && self.switch_depth <= 0 {
        self.report_error(
          "break 只能在循环或 switch 体内使用",
          loc,
          E3010_BreakOutsideLoop,
        )
      }
      Break(loc)
    }
    Continue(loc) => {
      if self.loop_depth <= 0 {
        self.report_error(
          "continue 只能在循环体内使用",
          loc,
          E3011_ContinueOutsideLoop,
        )
      }
      Continue(loc)
    }
    Switch(cond, body, loc) => {
      self.switch_depth += 1
      let (cond_type, new_cond) = self.resolve_expr_type(cond)
      if !self.is_int(cond_type) {
        self.report_error(
          "switch 条件必须是整数类型",
          loc,
          E3046_SwitchCondType,
        )
      }
      // #144（2026-10-18）：重复 case 值查重（C11 §6.8.4.2 constraint：
      // 同 switch 内两 case 常量值相同必须诊断——clang/gcc 均 error
      // "duplicate case value"）。收集遇嵌套 Switch 停（内层归内层自查）；
      // 求不出值的标签（变量形态）跳过——E3047 常量性检查已报。
      // 多个 default 标签同族报（clang "multiple default labels"）。
      let labels : Array[(Int64, @source.SourceLoc)] = []
      let default_count = collect_case_labels(self, body, labels)
      if default_count > 1 {
        self.report_error(
          "switch 内出现多个 default 标签（C 标准不允许）",
          loc,
          E3074_DuplicateCase,
        )
      }
      let seen_cases : Map[Int64, @source.SourceLoc] = Map([])
      for pair in labels {
        match seen_cases.get(pair.0) {
          Some(first_loc) =>
            self.report_error(
              "重复的 case 值 \{pair.0}（该值已出现在第 \{first_loc.line} 行）",
              pair.1,
              E3074_DuplicateCase,
            )
          None => seen_cases.set(pair.0, pair.1)
        }
      }
      let new_body = self.dispatch_stmt(body)
      self.switch_depth -= 1
      Switch(new_cond, new_body, loc)
    }
    Case(label, stmt, loc) => {
      let new_label : @ast.Expr? = match label {
        Some(l) => {
          let (label_type, new_l) = self.resolve_expr_type(l)
          if !self.is_int(label_type) {
            self.report_error(
              "case 标签必须是整数常量",
              loc,
              E3047_CaseNotConstant,
            )
          } else if !is_int_constant_expr(l) {
            // #50 批①（2026-10-10）：常量性检查——C11 §6.8.4.2 case
            // 标签须为整型常量表达式；旧检查只查类型放行变量形态
            // （`case n:` 静默，Clang "not an integer constant
            // expression" error）。最小判据 = 字面量（#define 宏在预
            // 处理已展开为字面量——语料 case NUMBER: 等 5 处不翻锚；
            // enum 常量/常量表达式形态随常量求值批扩展）
            self.report_error(
              "case 标签必须是常量表达式，不能使用变量 '\{expr_name_of(l)}'",
              loc,
              E3047_CaseNotConstant,
            )
          }
          Some(new_l)
        }
        None => None
      }
      let new_stmt = self.dispatch_stmt(stmt)
      Case(new_label, new_stmt, loc)
    }
    Goto(label, loc) => {
      if !self.func_labels.contains(label) {
        self.pending_gotos.push((label, loc))
      }
      Goto(label, loc)
    }
    Label(label, stmt, loc) => {
      if self.func_labels.contains(label) {
        // M09-C1（#433 批 B9 三批，2026-11-12）：独立码 E3093——修前借
        // E3001_VarRedeclared（文案对但 fix_suggestion 面向变量场景
        // 张冠李戴）
        self.report_error(
          "标签 '\{label}' 重复定义",
          loc,
          E3093_LabelRedeclared,
        )
      } else {
        self.func_labels.set(label, loc)
      }
      let new_stmt = self.dispatch_stmt(stmt)
      Label(label, new_stmt, loc)
    }
    RangeFor(_, _, _, _, _) =>
      // C++ 范围 for——C AST 不产（剔除登记，S9）；直通
      stmt
    Try(_, _, _) =>
      // try/catch：reserved-for-csharp 变体（C 解析路径零构造——parser
      // 语法层即拒）；E4001_ExceptionNotSupported 臂已随 4xxx C++ 死面
      // 摘除退役（#233），CS 批落地时重建诊断——直通（RangeFor 同款）。
      stmt
  }
}

///|
/// 条件检查：标量/指针/数组合法性 E3015 + 赋值表达式 W3050（直接
/// 赋值 / 二元运算两侧赋值两形态）。
fn TypeChecker::check_condition(
  self : TypeChecker,
  cond : @ast.Expr,
  ctx : String,
  loc : @source.SourceLoc,
) -> @ast.Expr {
  let (ty, new_cond) = self.resolve_expr_type(cond)
  if !self.is_scalar(ty) &&
    !(ty.kind() is TK_Pointer) &&
    !(ty.kind() is TK_Array) {
    self.report_error(
      "\{ctx} 必须是整数、浮点数或指针类型",
      loc,
      E3015_InvalidCondition,
    )
  }
  match new_cond {
    Assign(@ast.AssignOp::Assign, _, _, _, _) =>
      self.report_warning(
        "条件中使用了赋值运算符 '='，你是否想使用比较运算符 '=='？",
        loc,
        W3050_AssignInCondition,
      )
    Binary(op, left, right, oploc, _) => {
      if left is Assign(@ast.AssignOp::Assign, _, _, _, _) ||
        right is Assign(@ast.AssignOp::Assign, _, _, _, _) {
        self.report_warning(
          "条件中包含了赋值表达式，你是否想使用比较运算符 '=='？",
          loc,
          W3050_AssignInCondition,
        )
      }
      // 病 118 接线（#71，2026-10-11；**审阅 P2 降级 2026-10-13**）：条件
      // 顶层孤立位运算 | / & 且**任一操作数为比较/逻辑表达式**（bool 域
      // ——位运算作用于比较结果必是 ||/&& 误写，零歧义）时报 E1004。
      // 裸 `exp & 1` 位测试习语（lc_50/lc_78 语料在案）不报——首版「顶层
      // 即报」被语料实锤误伤。降级缘由：`if (a > 2 | b < 1)` 是合法 C
      //（位或作用于比较结果 0/1 域，clang -Wall -Wextra 静默接受）——
      // E 级硬错拒合法 C 与 #75 vitro_reject_clang_accept 桶清零方向冲突，
      // severity 降 W（码位保持；severity 由 report 通道决定）。
      if (op is BitOr || op is BitAnd) &&
        (is_bool_valued(left) || is_bool_valued(right)) {
        let logical_op = if op is BitOr { "||" } else { "&&" }
        let bit_op = if op is BitOr { "|" } else { "&" }
        self.report_warning(
          "条件中的单个 '\{bit_op}' 是位运算符——如果你想要逻辑运算符 '\{logical_op}'（Clang 下两者结果常不同），请写 '\{logical_op}'",
          oploc,
          E1004_UnsupportedOp,
        )
      }
    }
    _ => ()
  }
  new_cond
}

///|
/// bool 值域判定（病 118 E1004 判据侧）：比较/逻辑/Not 表达式在 C 中
/// 产出 int 0/1——位运算直接作用于它们必是 ||/&& 误写；字面量/裸变量/
/// 移位（位掩码习语）不在其列。
fn is_bool_valued(e : @ast.Expr) -> Bool {
  match e {
    Binary(op, _, _, _, _) =>
      op is Lt ||
      op is Le ||
      op is Gt ||
      op is Ge ||
      op is Eq ||
      op is Ne ||
      op is And ||
      op is Or
    Unary(@ast.UnaryOp::Not, _, _, _) => true
    _ => false
  }
}

///|
/// 单个变量声明处理（VarDecl 巨臂主体：auto/typeof 推导 → dims 检查 →
/// 初始化器四分支 → declare_var）。返回 (替换后类型, 改写后 init)。
/// extra_vars 不在此处理（dispatch_stmt 逐个调本函数——同主路径语义）。
fn TypeChecker::process_var_decl(
  self : TypeChecker,
  var_type : @ast.Type,
  name : String,
  init : @ast.Expr?,
  loc : @source.SourceLoc,
  is_static~ : Bool,
  is_register~ : Bool = false,
) -> (@ast.Type, @ast.Expr?) {
  // M09-C4（#433 批 B9 三批，2026-11-12）：`int x = x;` 自引用值读取
  // 零提示——predeclared 机制（#75）使其静默通过（clang -Wuninitialized
  // 对自身初始化中值读取给警，UB）。裸 Identifier 同名形态报 W3094；
  // sizeof/&/外部同名变量等合法面不误伤（本函数语境=块内局部声明，
  // 全局 globals 走 check 主流程不经此）。
  match init {
    Some(@ast.Expr::Identifier(init_name, _, _)) =>
      if init_name == name {
        self.report_warning(
          "变量 '\{name}' 在自身的初始化器中被读取——读取发生在初始化完成前，值未定义（是否想引用外部同名变量？）",
          loc,
          W3094_SelfInitReference,
        )
      }
    _ => ()
  }
  ignore(name)
  // Auto type deduction（#233 清源，2026-10-25）：Type::Auto 仅 cpp_mode
  // parser 构造（C 模式下 auto 是存储类直接吞掉——parser/type_.mbt），
  // C 解析路径零生产；E4025_AutoRequiresInitializer 臂已随 4xxx C++ 死
  // 面摘除退役。全局路径的 auto 替换（typeck.mbt）保留——机制面共用。
  let var_type_1 : @ast.Type = var_type
  // resolve_template_id：C++ 模板实例化（剔除登记，S9）
  // typeof type deduction
  // M05-A3（#433 批 B9 三批，2026-11-12）：定型一律取 **typeof 操作数**
  // 类型（C23 语义——`char c; typeof(c) x = 300;` 的 x 是 char、
  // sizeof(x)=1，clang c2x 实测）；修前 Some(init) 分支用初始化器类型
  // 推导（auto 式）令 x 定型 int（sizeof 4，js+native 双臂实锤）。
  // init 不再参与定型，只走后续赋值兼容检查（四分支照旧）。嵌套形态
  //（Pointer(Typeof)/Array(Typeof)）取树内首个 Typeof 操作数。
  let var_type_2 : @ast.Type = if type_has_typeof(var_type_1) {
    let deduced : @ast.Type = match first_typeof_operand(var_type_1) {
      Some(operand) => {
        // 需要临时取出表达式来推断类型（resolve 改写丢弃——Typeof
        // 节点内的 expr 不更新，Rust 同形）
        let (d, _) = self.resolve_expr_type(operand)
        d
      }
      None =>
        // 理论不可达（type_has_typeof 已过滤）；fail-safe 退化旧行为
        match init {
          Some(init_expr) => {
            let (d, _) = self.resolve_expr_type(init_expr)
            d
          }
          None => @ast.Type::int()
        }
    }
    resolve_typeof_in_type(var_type_1, deduced)
  } else {
    var_type_1
  }
  // #265（2026-10-22）：cast/sizeof 维数误判 VLA 的常量二次折叠——
  // 须在 dims 合法性检查之前（折出定长后负/零/缺尺寸检查才接得上）
  let var_type_2 : @ast.Type = self.refold_vla_const_dims(var_type_2)
  // 只有 C++ 构造函数初始化需要提前声明变量（try_process_ctor_init——
  // 剔除登记，C 恒 false：普通变量（尤其数组）必须在初始化处理后声明，
  // 否则符号表类型无法反映 check_array_initializer 推断的尺寸）
  // U1#12：数组尺寸合法性（负/零/缺尺寸且无初始化器）——has_init_list
  // = true 时允许 `int t[]={...}` 推断尺寸；StringLiteral（char s[]=
  // "..."）同样可推断，不得误拒
  if var_type_2.is_array() {
    let has_init_list = init is Some(InitList(_, _, _)) ||
      init is Some(StringLiteral(_, _, _))
    self.check_array_dims_legality(var_type_2, has_init_list, loc)
  }
  // #145：值形态 struct/union 完整性（前向声明后声明变量 → E3076；
  // 数组下钻、指针豁免——check_type_complete 头注）
  self.check_type_complete(var_type_2, loc)
  // #75 缺口 2（2026-10-12）：`int *p = malloc(n * sizeof *p)`——C 标准
  // 作用域规则（C11 6.2.1p2：声明符的作用域始于声明符结束=初始化器
  // 开始处）允许初始化器引用**自身**。declare_var 后置是数组尺寸推断
  // 所需（`int a[]={...}` 先算尺寸再登记），对标量声明无此约束——
  // 标量面**前置登记**（final declare 仍随后覆盖，双写幂等）；
  // 数组/聚合面维持后置（初始化器引用自身数组本就非合法 C）。
  let predeclared = init is Some(_) &&
    !var_type_2.is_array() &&
    !(var_type_2.kind() is TK_Struct || var_type_2.kind() is TK_Union)
  // 二轮审阅 P2（2026-10-17）：前置登记仅当符号**缺席**——同名已存在
  // （重声明/参数同名）时跳过，让尾部 final declare 单点报 E3001。
  // 旧形态此处先报一次（declare_var 对非 predeclared existing 报错
  // 且不清 predeclared 态）+ final 再报一次 = 双报（clang 单报）。
  if predeclared && !(self.lookup_var(name) is Some(_)) {
    self.declare_var(
      name,
      var_type_2,
      is_global=false,
      is_extern=false,
      is_static~,
      predeclared=true,
      is_register~,
    )
  }
  // 初始化器四分支（Call-init 分支与 else 对 C 等价合并——文件头登记）
  let (final_ty, new_init) : (@ast.Type, @ast.Expr?) = match init {
    Some(init_expr) =>
      if var_type_2.is_array() {
        let (t, i) = self.check_array_initializer(var_type_2, init_expr, loc)
        (t, Some(i))
      } else if (
          var_type_2.kind() is TK_Struct || var_type_2.kind() is TK_Union
        ) &&
        init_expr is InitList(_, _, _) {
        let i = self.check_struct_initializer(var_type_2, init_expr, loc)
        (var_type_2, Some(i))
      } else {
        // 深挖批（2026-10-18，C11 6.7.9p11）：标量目标的初始化器大括号
        // 包裹解包——`int x = {5}` ≡ `int x = 5`（多余元素 W3005 取首，
        // clang -Wexcess 口径）；聚合目标已在前两分支分流，此处安全
        let init_expr = match self.unwrap_scalar_braces(init_expr, loc) {
          Some(u) => u
          None => init_expr
        }
        // W0-4：char 变量的字符常量/值域内整常量初始化是 C 惯用写法，豁免窄化警告
        //（#424 B1 遗留：域按目标符号性 + Neg 字面量臂）
        let (init_type, resolved) = self.resolve_expr_type(init_expr)
        let suppress = var_type_2.kind() is TK_Char &&
          is_char_safe_initializer(resolved, var_type_2.is_unsigned())
        if suppress {
          self.char_narrow_suppress = true
        }
        let assignable = self.check_assignable(
          var_type_2,
          init_type,
          loc,
          value_expr=resolved,
        )
        if suppress {
          self.char_narrow_suppress = false
        }
        if !assignable {
          self.report_error(
            "类型不匹配：无法将 '\{init_type.to_c_string()}' 赋值给 '\{var_type_2.to_c_string()}'",
            loc,
            E3004_TypeMismatch,
          )
          (var_type_2, Some(resolved))
        } else {
          // C++ reference binding lvalue check（剔除登记——Reference C 不产）
          (var_type_2, Some(insert_implicit_cast(resolved, var_type_2)))
        }
      }
    None => (var_type_2, None)
  }
  // #142/#151：函数内 static 初始化器是常量表达式域（C11 §6.6）——
  // 与文件作用域同款折叠+诊断（codegen 静态初始化路径只认字面量，
  // 表达式形态静默置 0 / 非常量形态零诊断均在此修）
  let final_init : @ast.Expr? = if is_static {
    match new_init {
      Some(ie) =>
        if final_ty.is_array() ||
          final_ty.kind() is TK_Struct ||
          final_ty.kind() is TK_Union {
          Some(self.fold_static_aggregate(final_ty, ie))
        } else {
          Some(self.fold_static_init(final_ty, ie))
        }
      None => None
    }
  } else {
    // #517 P3-13（C2）：局部（非 static）声明的常量初始化器静态探测——
    // W3098（全局/静态形态走 E3075 拒编译；局部运行期求值，静态预警）
    match new_init {
      Some(ie) => self.warn_const_eval_failure(ie)
      None => ()
    }
    new_init
  }
  self.declare_var(
    name,
    final_ty,
    is_global=false,
    is_extern=false,
    is_static~,
    is_register~,
    loc~,
  )
  (final_ty, final_init)
}

///|
/// 函数调用实参检查（类型检查 + 隐式转换插入；引用参数隐式取地址为
/// C++ 剔除登记）。
fn TypeChecker::check_and_adjust_call_args(
  self : TypeChecker,
  name : String,
  param_types : Array[@ast.Type],
  args : Array[@ast.Expr],
  loc : @source.SourceLoc,
) -> Unit {
  let count = if args.length() < param_types.length() {
    args.length()
  } else {
    param_types.length()
  }
  for i in 0..<count {
    let (arg_type, new_arg) = self.resolve_expr_type(args[i])
    args[i] = new_arg
    if !self.check_assignable(param_types[i], arg_type, loc, value_expr=args[i]) {
      self.report_error(
        "函数 '\{name}' 第 \{i + 1} 个参数类型不匹配",
        loc,
        E3038_FuncArgType,
      )
    } else {
      args[i] = insert_implicit_cast(new_arg, param_types[i])
    }
  }
}

///|
/// 用户函数检查四级回退（Rust `check_user_func` 同构；第三级模板隐式
/// 实例化为 C++ 剔除登记）：funcs → static_func_sigs（E3058 跨文件
/// 可见性）→ bytecode_libc_sig 表 → E3036。
fn TypeChecker::check_user_func(
  self : TypeChecker,
  name : String,
  args : Array[@ast.Expr],
  loc : @source.SourceLoc,
) -> @ast.Type {
  match self.funcs.get(name) {
    Some(sym) => {
      // #214（2026-10-22，C99 §6.5.1p2 隐式声明废弃）：非 static 函数的
      // 前向序使用（调用点早于任何原型/定义，首声明位置之后无原型
      //——同文件近似）——clang C99 起默认 error，教学口径 warning 提示
      // 补原型（static 形态已有 E3058 error 在下面分支）。PR #344 审阅
      // P2-1（2026-10-28）：列级判定（同行形态连 W3085 都不给的漏报
      // 收口）。#433 批 B9 三批（2026-11-12，M09-A5）：补文件门——
      // 跨文件拼接序行号不可比（文案「第 N 行才声明」指向另一文件，
      // 用户无法在拼接语境修复）；门按 file_boundaries 判「两行号同
      // 文件」（gateway 拼接层直通；空表 = 单文件语境恒过，行为与旧
      // 判据一致——parser 不写 FuncDecl.source_file，按符号 source_file
      // 判恒同值不可用，见 TypeChecker.file_boundaries 头注）
      if self.file_of_line(loc.line) == self.file_of_line(sym.first_decl_line) &&
        (
          loc.line < sym.first_decl_line ||
          (loc.line == sym.first_decl_line && loc.column < sym.first_decl_col)
        ) {
        self.report_warning(
          "函数 '\{name}' 在声明之前被调用（第 \{sym.first_decl_line} 行才声明）——C99 起隐式函数声明已废弃，请补前置原型",
          loc,
          W3085_ImplicitFuncDecl,
        )
      }
      let filled = self.try_fill_default_args(args, sym.param_defaults)
      if !filled ||
        args.length() < sym.param_types.length() ||
        (args.length() != sym.param_types.length() && !sym.is_variadic) {
        self.report_error(
          "函数 '\{name}' 参数数量不匹配：期望 \{sym.param_types.length()}，实际 \{args.length()}",
          loc,
          E3037_FuncArgCount,
        )
      } else {
        self.check_and_adjust_call_args(name, sym.param_types, args, loc)
        if sym.is_variadic {
          for i in sym.param_types.length()..<args.length() {
            let (_, new_arg) = self.resolve_expr_type(args[i])
            args[i] = apply_default_argument_promotions(new_arg)
          }
        }
      }
      sym.return_type
    }
    None =>
      match self.static_func_sigs.get(name) {
        Some(sym) => {
          match self.static_func_files.get(name) {
            Some(files) =>
              if !files.contains(self.current_file) {
                self.report_error(
                  "static 函数 '\{name}' 在其他文件中不可见",
                  loc,
                  E3058_StaticFuncAccess,
                )
                return @ast.Type::void_type()
              } else if loc.line < sym.first_decl_line ||
                (
                  loc.line == sym.first_decl_line &&
                  loc.column < sym.first_decl_col
                ) {
                // #50 批①（2026-10-10）：前向序——使用点早于任何声明/
                // 定义（无前置原型）= 对齐 Clang use-before-declaration
                //（同文件形态；原型先行则 first_decl_line 小、合法放行）。
                // PR #344 审阅 P2-1：列级判定（同行形态收口）
                self.report_error(
                  "static 函数 '\{name}' 在声明之前被使用（第 \{sym.first_decl_line} 行才声明）",
                  loc,
                  E3058_StaticFuncAccess,
                )
              }
            None => ()
          }
          let filled = self.try_fill_default_args(args, sym.param_defaults)
          if !filled ||
            args.length() < sym.param_types.length() ||
            (args.length() != sym.param_types.length() && !sym.is_variadic) {
            self.report_error(
              "函数 '\{name}' 参数数量不匹配：期望 \{sym.param_types.length()}，实际 \{args.length()}",
              loc,
              E3037_FuncArgCount,
            )
          } else {
            self.check_and_adjust_call_args(name, sym.param_types, args, loc)
            if sym.is_variadic {
              for i in sym.param_types.length()..<args.length() {
                let (_, new_arg) = self.resolve_expr_type(args[i])
                args[i] = apply_default_argument_promotions(new_arg)
              }
            }
          }
          sym.return_type
        }
        None =>
          // 模板隐式实例化（第三级）——C++ 剔除登记
          // 第四级：Bytecode Libc 函数在 codegen 期预注册（表照搬自
          // Rust bytecode_libc_sig——N4 漂移登记见 libc 包）
          match @libc.bytecode_libc_sig(name) {
            Some((ret_ty, param_types)) => {
              if args.length() != param_types.length() {
                self.report_error(
                  "函数 '\{name}' 参数数量不匹配：期望 \{param_types.length()}，实际 \{args.length()}",
                  loc,
                  E3037_FuncArgCount,
                )
              } else {
                for i in 0..<param_types.length() {
                  let (arg_type, new_arg) = self.resolve_expr_type(args[i])
                  args[i] = new_arg
                  if !self.check_assignable(
                      param_types[i],
                      arg_type,
                      loc,
                      value_expr=args[i],
                    ) {
                    self.report_error(
                      "函数 '\{name}' 第 \{i + 1} 个参数类型不匹配",
                      loc,
                      E3038_FuncArgType,
                    )
                  } else {
                    args[i] = insert_implicit_cast(new_arg, param_types[i])
                  }
                }
              }
              ret_ty
            }
            None =>
              // #96（2026-10-15）：引擎已知不支持的标准库函数（支持矩阵
              // §5.5 排除项）独立分流——E3036 的「未定义函数」措辞 +
              // fix_suggestion「添加原型声明」对该类缺口是无效建议（加
              // 了原型照样编译不过），且 int 兜底返回类型会级联出与真因
              // 无关的假阳性（issue 实测 getenv 例 E3054/E3004 两条）。
              // 返回真实签名类型：E3073 之后的类型链正常走（#8 单错口径
              // 延伸）；参数不查（单错原则——clang 对真未定义调用也单错）
              match @libc.unsupported_libc_sig(name) {
                Some((ret_ty, _param_types)) => {
                  self.report_error(
                    "本引擎未实现标准库函数 '\{name}'（vitro 教学子集不支持——添加原型声明无效，见标准库支持矩阵排除清单）",
                    loc,
                    E3073_UnsupportedLibcFunc,
                  )
                  ret_ty
                }
                None => {
                  self.report_error(
                    "未定义的函数 '\{name}'",
                    loc,
                    E3036_UndefinedFunc,
                  )
                  // 审阅 P1-2（2026-10-07）：返回 int 兜底（C 隐式 int 口径）
                  // ——void 会让  级联 E3014「返回类型不匹配」
                  //（#8 修复的 E3036 单错目标被次级错误破坏；Clang 单错）
                  @ast.Type::int()
                }
              }
          }
      }
  }
}

///|
/// 若 args 长度不足且缺失的尾部参数均有默认值，则把默认参数表达式
/// 追加到 args 中（C 子集 param_defaults 恒空——照搬通用形态）。
fn TypeChecker::try_fill_default_args(
  self : TypeChecker,
  args : Array[@ast.Expr],
  param_defaults : Array[@ast.Expr?],
) -> Bool {
  ignore(self)
  if args.length() >= param_defaults.length() {
    return true
  }
  // 只允许尾部缺失，中间缺失视为不匹配
  for d in param_defaults[args.length():] {
    if d is None {
      return false
    }
  }
  for d in param_defaults[args.length():] {
    match d {
      Some(expr) => args.push(expr)
      None => continue // D14：尾部默认参数必有值——跳过而非 panic
    }
  }
  true
}

// ---------- auto / typeof 类型推导（Rust decl_types.rs 照搬）----------

///|
/// 类型树中含 Auto（指针/数组包裹递归；Reference/RValueRef 为 C++ 变体
/// 剔除——C 类型不产）。
fn type_has_auto(ty : @ast.Type) -> Bool {
  match ty {
    Auto => true
    Pointer(pointee, _) => type_has_auto(pointee)
    Array(element, _, _, _, _, _) => type_has_auto(element)
    _ => false
  }
}

///|
/// 类型树中含 Typeof。
fn type_has_typeof(ty : @ast.Type) -> Bool {
  match ty {
    Typeof(_, _, _) => true
    Pointer(pointee, _) => type_has_typeof(pointee)
    Array(element, _, _, _, _, _) => type_has_typeof(element)
    _ => false
  }
}

///|
/// 取类型树内首个 Typeof 节点的操作数（M05-A3，#433 批 B9 三批
/// 2026-11-12）：typeof 定型的 replacement 来源——`typeof(c) x = 300;`
/// 取 c 的类型而非 init 的。嵌套形态（Pointer(Typeof)/Array(Typeof)）
/// 深取首个；树内多个 Typeof 罕见（教学子集不建模），首个性足够。
fn first_typeof_operand(ty : @ast.Type) -> @ast.Expr? {
  match ty {
    Typeof(expr, _, _) => Some(expr)
    Pointer(pointee, _) => first_typeof_operand(pointee)
    Array(element, _, _, _, _, _) => first_typeof_operand(element)
    _ => None
  }
}

///|
/// C23 typeof_unqual：剥离**顶层**限定符（const/volatile 语义在教学
/// 子集仅建模 is_const）；嵌套层保持不变——typeof_unqual 与 typeof 的
/// 唯一区别。
fn strip_top_level_qualifiers(ty : @ast.Type) -> @ast.Type {
  ty.set_const(false)
}

///|
/// 将类型树中的 Typeof 节点替换为 replacement（嵌套递归；unqual 先剥
/// 顶层限定符再套 is_const——C23 typeof_unqual）。
fn resolve_typeof_in_type(ty : @ast.Type, replacement : @ast.Type) -> @ast.Type {
  match ty {
    Typeof(_, is_const, unqual) => {
      let mut t = replacement
      if unqual {
        t = strip_top_level_qualifiers(t)
      }
      // M05-A2（#433 批 B9 三批，2026-11-12）：OR 合并——Typeof 节点自身
      // 无 const 标记时不清掉操作数传导的 const（修前覆写令
      // `typeof(const 数组元素)` 丢 const 误收）；unqual 分支 strip 后
      // is_const()=false，OR 不改 typeof_unqual 语义
      t.set_const(is_const || t.is_const())
    }
    Pointer(pointee, is_const) =>
      Pointer(resolve_typeof_in_type(pointee, replacement), is_const)
    Array(element, array_size, dims, is_const, is_vla, vla_dims) =>
      Array(
        resolve_typeof_in_type(element, replacement),
        array_size,
        dims,
        is_const,
        is_vla,
        vla_dims,
      )
    _ => ty
  }
}

///|
/// 将类型树中的 Auto 节点替换为 replacement（嵌套递归）。
fn replace_auto_in_type(ty : @ast.Type, replacement : @ast.Type) -> @ast.Type {
  match ty {
    Auto => replacement
    Pointer(pointee, is_const) =>
      Pointer(replace_auto_in_type(pointee, replacement), is_const)
    Array(element, array_size, dims, is_const, is_vla, vla_dims) =>
      Array(
        replace_auto_in_type(element, replacement),
        array_size,
        dims,
        is_const,
        is_vla,
        vla_dims,
      )
    _ => ty
  }
}

// deduce_auto_type（auto 初始化表达式定型，Rust cpp_auto.rs C 子集照搬）
// 已随 #233 清源退役（2026-10-25）：唯一消费点 = process_var_decl 的
// auto 推导块（Type::Auto 仅 cpp_mode parser 构造，C 路径零生产——
// 详见 process_var_decl 头注）；CS/C++ 前端批若复活 Auto 推导时重建。

///|
/// 表达式是否涉及数组或指针（W3051 for-条件 Le off-by-one 判据；
/// 历史蓝本 convert.rs 同形）。
fn TypeChecker::expr_involves_array_or_pointer(
  self : TypeChecker,
  expr : @ast.Expr,
) -> Bool {
  match expr {
    Index(_, _, _, _) => true
    Identifier(name, _, _) =>
      match self.lookup_var(name) {
        Some(sym) => sym.ty.is_array() || sym.ty.kind() is TK_Pointer
        None => false
      }
    Binary(_, left, right, _, _) =>
      self.expr_involves_array_or_pointer(left) ||
      self.expr_involves_array_or_pointer(right)
    Unary(_, operand, _, _) => self.expr_involves_array_or_pointer(operand)
    Assign(_, left, right, _, _) =>
      self.expr_involves_array_or_pointer(left) ||
      self.expr_involves_array_or_pointer(right)
    Ternary(cond, then_branch, else_branch, _, _) =>
      self.expr_involves_array_or_pointer(cond) ||
      self.expr_involves_array_or_pointer(then_branch) ||
      self.expr_involves_array_or_pointer(else_branch)
    _ => false
  }
}

///|
/// 表达式简名提取（#50 批① E3047 文案用：case 非常量时点名变量；
/// Identifier 取名、其余形态给形态名）。
fn expr_name_of(e : @ast.Expr) -> String {
  match e {
    Identifier(n, _, _) => n
    _ => "非常量表达式"
  }
}

///|
/// 整型常量表达式结构判定（#50 审阅 P1-1 修复：判据按语义不绑节点形态——
/// `case -1:`/`case 1+2:` 是 Unary/Binary 包 Literal，原 Literal 单形态判据
/// 假阳性拒合法 C〔Clang 干净〕）。结构递归不求值：字面量 / 一元
/// Neg·Not·BitNot·Pos（Pos 审阅 P1② 2026-10-11 补——一元 + 常量折叠
/// 族漏连坐，`case +7:` 此前 E3047 假阳性）/ 二元算术·位·移位（比较逻辑结果亦常量但 case 罕见，
/// 从最小集）；变量引用不在其列。求值域（W3051 越界比较）另走
/// const_int_value——Binary 结构不求值（除零面留白）。
fn is_int_constant_expr(e : @ast.Expr) -> Bool {
  match e {
    Literal(_, _, _) => true
    Unary(op, inner, _, _) =>
      (op is Neg || op is Not || op is BitNot || op is Pos) &&
      is_int_constant_expr(inner)
    Binary(op, l, r, _, _) =>
      is_const_int_binary_op(op) &&
      is_int_constant_expr(l) &&
      is_int_constant_expr(r)
    _ => false
  }
}

///|
/// 常量整型二元算子集（is_int_constant_expr 的 Binary 臂）。
fn is_const_int_binary_op(op : @ast.BinaryOp) -> Bool {
  op is Add ||
  op is Sub ||
  op is Mul ||
  op is Div ||
  op is Mod ||
  op is BitAnd ||
  op is BitOr ||
  op is BitXor ||
  op is Shl ||
  op is Shr
}

///|
/// 常量下标求值（#50 审阅 P2-3 修复：`a[-1]` 的 -1 是 Unary(Neg, Literal)，
/// 原仅匹配 Literal 使负值臂不可达）。Literal/Neg/Pos/Not/BitNot 五形求值
/// （#426 批 4：Not 逻辑非 0/1 与 BitNot 位非分臂——旧 Not 臂误按 ~ 求值）；其余常量
/// 结构（Binary 如 1+2）返回 None——常量性由 is_int_constant_expr 放行、
/// 值域不比（渐进：求值面留白除零）。
fn const_int_value(e : @ast.Expr) -> Int32? {
  match e {
    Literal(v, _, _) => Some(v)
    Unary(op, inner, _, _) =>
      if op is Neg {
        match const_int_value(inner) {
          Some(v) => Some(-v)
          None => None
        }
      } else if op is Pos {
        // 审阅 P1②/E5（#71，2026-10-11）：头注声称「Literal/Neg/Pos 三形」
        // 实无 Pos 分支——补齐（恒等透传）
        const_int_value(inner)
      } else if op is Not {
        // #426 批 4 修 S1：`!`（逻辑非）→ 0/1——旧此臂注释写「~（按位
        // 取反）」却匹配 Not，按 ~v=-v-1 求值致 `a[!0]` 折 -1 触发 W3051
        // 「下标为负数」假警（clang 零警告；js/native 双臂实锤）
        match const_int_value(inner) {
          Some(v) => Some(if v == 0 { 1 } else { 0 })
          None => None
        }
      } else if op is BitNot {
        // ~（按位取反）：二补码代数式 ~v = -v - 1（旧落 else None——
        // is_int_constant_expr 放行 BitNot 但求值面缺臂）
        match const_int_value(inner) {
          Some(v) => Some(-v - 1)
          None => None
        }
      } else {
        None
      }
    _ => None
  }
}
