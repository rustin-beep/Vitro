// 蓝本注记：文内 Rust 源引用（`*.rs` 路径/行号/符号）均为档案态蓝本——tag rust-oracle-freeze（2026-10-05 删区），现为本仓自主基线。

///|
/// #421（2026-11-03）：嵌套聚合定义的帧栈——parse_struct_body 迭代化的
/// 挂起/恢复载体（外层 body 进行到一半遇内层 `struct|union … {}` 时压栈
/// 保存现场，内层收口后弹出续跑后半段——anonymous 表/声明器组）。
priv struct NestFrame {
  name : String
  loc : @source.SourceLoc
  // 本层聚合位（收口 push parsed_aggregates 用——union 记录正确性
  // 依赖它，M03-A1 同款语义）
  agg_union : Bool
  fields : Array[@ast.StructField]
  // 拦截段上下文（恢复后半段所需）：进入内层的 union 位与内层名
  nested_union : Bool
  nested_name : String
}

///|
/// 声明族（照搬 Rust `decl.rs`）：struct/union/typedef/enum/函数声明 +
/// C++ class/template 声明 + enum 常量求值器。
///
/// `eval_enum_const` 的 checked 语义照搬（U1#9：MoonBit `Int` 静默回绕
/// 与 Rust release UB 同危险——显式溢出检查返回 None 走"非常量表达式"
/// 诊断）；sizeof 折叠经 `@ast.compute_type_size`（空表场景）。
///
/// #421（2026-11-03）：嵌套聚合定义链迭代化——原形态 `parse_struct_body`
/// 对成员位置的 `struct|union … {}` 自递归（每层一帧 wasm 栈 ~400B），
/// 深链语料在 runtime 栈预算下 StackOverflow（wasmtime 512KiB 默认 1500
/// 层临界，W4 第四臂唯一 TRAP_ONE；V8 默认 6000 层）。改为显式 NestFrame
/// 栈：遇内层压栈保存现场、内层收口后弹出续跑后半段（anonymous 表 +
/// 声明器组）——栈深不再受 runtime 预算约束（陷阱 28 同族处方）。AST
/// 产出与原递归逐字段同构（frames 转移的是同一 Array 引用）。
fn Parser::parse_struct_body(
  self : Parser,
  name : String,
  loc : @source.SourceLoc,
  depth : Int32,
  is_union~ : Bool = false,
) -> @ast.StructDecl {
  ignore(self.consume(LBrace, "预期 '{'"))
  let frames : Array[NestFrame] = []
  // 当前层状态（入口层）
  let mut cur_name = name
  let mut cur_loc = loc
  let mut cur_agg_union = is_union
  let mut cur_fields : Array[@ast.StructField] = []
  // 续点状态：内层 decl 完成后待执行的拦截段后半（resume_decl 非空即在）
  let mut resume_decl : @ast.StructDecl? = None
  let mut resume_union = false
  let mut resume_name = ""
  let mut stall_close = false
  while true {
    if resume_decl is Some(decl) {
      // ── 拦截段后半（原递归返回点）：内层 decl 归表 + 声明器组 ──
      let base = if resume_union {
        self.anonymous_unions.push(decl)
        @ast.Type::union_type(resume_name)
      } else {
        self.anonymous_structs.push(decl)
        @ast.Type::struct_type(resume_name)
      }
      // 无声明器：匿名成员（字段名空——typeck/codegen 按链穿透访问）
      if self.check(Semicolon) {
        ignore(self.advance())
        cur_fields.push({ ty: base, name: "", })
      } else {
        // 带声明器组（`union {...} u, v;`）
        let d = self.parse_declarator(base, depth)
        cur_fields.push({ ty: d.0, name: d.1, })
        while self.match_token(Comma) {
          let ex = self.parse_declarator(base, depth)
          cur_fields.push({ ty: ex.0, name: ex.1, })
        }
        ignore(self.consume(Semicolon, "预期 ';'"))
      }
      resume_decl = None
      continue
    }
    if stall_close || self.check(RBrace) || self.is_at_end() {
      // ── 本层收口 ──
      ignore(self.consume(RBrace, "预期 '}'"))
      // issue #13（2026-10-06）：聚合表单点收口（全路径经此——tag/匿名/
      // 嵌套/typedef），供 static_assert 的 sizeof 折叠
      self.parsed_aggregates.push((cur_name, cur_agg_union, cur_fields))
      let done : @ast.StructDecl = {
        loc: cur_loc,
        name: cur_name,
        fields: cur_fields,
        is_forward: false,
      }
      if frames.length() == 0 {
        return done
      }
      let f = frames.remove(frames.length() - 1)
      // 恢复外层现场 + 续点（后半段用拦截段保存的 union 位与内层名）
      resume_decl = Some(done)
      resume_union = f.nested_union
      resume_name = f.nested_name
      cur_name = f.name
      cur_loc = f.loc
      cur_agg_union = f.agg_union
      cur_fields = f.fields
      stall_close = false
      continue
    }
    // 嵌套 enum 定义拦截（issue #15 成员形状，2026-10-06）：
    // `enum [tag] {...} [声明器组] ;` ——常量经 program_sink 注册全局
    if self.check(Enum) {
      let has_tag = self.peek(1).ty == Identifier
      let has_body = if has_tag {
        self.peek(2).ty == LBrace
      } else {
        self.peek(1).ty == LBrace
      }
      if has_body {
        let (_, underlying) = self.parse_enum_core(depth)
        if self.check(Semicolon) {
          ignore(self.advance())
          continue
        }
        let d = self.parse_declarator(underlying, depth)
        cur_fields.push({ ty: d.0, name: d.1, })
        while self.match_token(Comma) {
          let ex = self.parse_declarator(underlying, depth)
          cur_fields.push({ ty: ex.0, name: ex.1, })
        }
        ignore(self.consume(Semicolon, "预期 ';'"))
        continue
      }
    }
    // 嵌套聚合定义拦截（issue #7 销案，2026-10-06）：成员位置的
    // `struct|union [tag] { body } [声明器组] ;` ——含匿名（无声明器，
    // 字段名空串——C11 匿名成员直接访问由 typeck 穿透）与带 tag 两形
    if self.check(Struct) || self.check(Union) {
      let is_union = self.check(Union)
      let has_tag = self.peek(1).ty == Identifier
      let has_body = if has_tag {
        self.peek(2).ty == LBrace
      } else {
        self.peek(1).ty == LBrace
      }
      if has_body {
        let kw_loc = self.current().loc
        ignore(self.advance()) // struct/union
        let decl_name = if has_tag {
          self.advance().text
        } else if is_union {
          "__anon_union_\{self.pos}"
        } else {
          "__anon_struct_\{self.pos}"
        }
        // #421：压栈保存外层现场，转入内层 body（原递归调用点）。
        // M03-A1 处方（2026-11-02，#433 第二批）语义保留：is_union
        // 透传——union 记进 parsed_aggregates（嵌套/局部 union 的
        // _Static_assert(sizeof(...)) 折叠链，运行时 sizeof 正确；
        // clang 全形态接受）
        frames.push({
          name: cur_name,
          loc: cur_loc,
          agg_union: cur_agg_union,
          fields: cur_fields,
          nested_union: is_union,
          nested_name: decl_name,
        })
        cur_name = decl_name
        cur_loc = @source.SourceLoc::new(kw_loc.line, kw_loc.column)
        cur_agg_union = is_union
        cur_fields = []
        ignore(self.consume(LBrace, "预期 '{'"))
        continue
      }
    }
    let field_checkpoint = self.pos
    let base_type = self.parse_base_type(depth)
    // C11 §6.7.2.1p1 约束：struct/union 成员声明不允许存储类说明符
    //（extern/typedef 走各自既有拒绝路径；static/register/auto 被
    // 限定符循环吞入 pending——此处收割即诊断，参数列表 #77 同款；
    // 三个 take 不可短路合并，漏 take 即残留染后续成员）
    let member_static = self.take_pending_static()
    let member_register = self.take_pending_register()
    let member_auto = self.take_pending_auto()
    if member_static || member_register || member_auto {
      let mut kws = ""
      if member_static {
        kws = "static"
      }
      if member_register {
        kws = if kws == "" { "register" } else { "\{kws}/register" }
      }
      if member_auto {
        kws = if kws == "" { "auto" } else { "\{kws}/auto" }
      }
      let cur = self.current()
      self.errors.push({
        message: "成员声明不允许存储类说明符 '\{kws}'——C11 §6.7.2.1（clang 同判 type name does not allow storage class to be specified）",
        line: cur.loc.line,
        column: cur.loc.column,
        code: @diag.ErrorCode::E1006_UnsupportedFeature.code(),
      })
    }
    // #182 D-5（2026-10-19，C11 §6.7.2.1p5 约束）：成员位置的裸函数
    // 声明器（`int f(void);`——非 `int (*f)(void);` 显式指针形态）是
    // 约束违反，clang/gcc 双 error "field declared as a function"。
    // 判定须在声明器树层：interpret 层把函数声明器统一 decay 成
    // Pointer(Function) 后与显式函数指针同形不可分。树头 Function 且
    // inner 首 node 非 Pointer = 裸形态（Pointer = 显式 `(*f)` decay
    // 层；Array(Pointer) = `(*f[2])` 指针数组族）
    let dguard5 = DeclaratorGuard::init()
    let r5 = self.parse_declarator_node(dguard5, false, true, depth)
    match r5.0 {
      Function(inner, _, _) =>
        match inner {
          Pointer(_) => ()
          Array(inner2, _) =>
            match inner2 {
              Pointer(_) => ()
              _ =>
                self.errors.push({
                  message: "结构体成员不能是函数类型或函数数组——C 不支持成员函数；要存函数请用函数指针成员，如 `int (*f)(void);`",
                  line: self.current().loc.line,
                  column: self.current().loc.column,
                  code: @diag.ErrorCode::E3082_FuncTypeField.code(),
                })
            }
          _ =>
            self.errors.push({
              message: "结构体成员不能是函数类型——C 不支持成员函数；要存函数请用函数指针成员，如 `int (*f)(void);`",
              line: self.current().loc.line,
              column: self.current().loc.column,
              code: @diag.ErrorCode::E3082_FuncTypeField.code(),
            })
        }
      _ => ()
    }
    let field_name = match r5.1 {
      Some(n) => n
      None => ""
    }
    let field_ty = self.interpret_declarator_node(r5.0, base_type, depth)
    let d = (field_ty, field_name)
    if self.pos == field_checkpoint {
      ignore(self.advance())
      // 零推进熔断（原 break 出成员循环→收口；迭代化转标志）
      stall_close = true
      continue
    }
    cur_fields.push({ ty: d.0, name: d.1, })
    while self.match_token(Comma) {
      // 对抗批挖出（2026-10-19）：逗号后只能是声明器（`int a, b;`）；
      // 出现类型关键字 = 重复声明说明符（`int a, int b`）非法 C，clang
      // "expected ';' / member name"——旧形态被当声明器名误收
      if self.is_type_token() {
        self.errors.push({
          message: "成员声明里的逗号后不能跟类型名——同一声明写多个成员请省略重复类型（`int a, b;`），或用分号分开两条声明",
          line: self.current().loc.line,
          column: self.current().loc.column,
          code: @diag.ErrorCode::E2005_ExpectedSemicolon.code(),
        })
        // 恢复对齐：跳到分号/右花括号，继续解析后续成员
        while !self.check(Semicolon) && !self.check(RBrace) && !self.is_at_end() {
          ignore(self.advance())
        }
        if self.check(Semicolon) {
          ignore(self.advance())
        }
        continue
      }
      let ex = self.parse_declarator(base_type, depth)
      cur_fields.push({ ty: ex.0, name: ex.1, })
    }
    ignore(self.consume(Semicolon, "预期 ';'"))
  }
  // while true 表达式兜底（所有出口在收口分支 return——此处不可达）
  abort("unreachable：parse_struct_body 收口分支必然 return")
}

///|
fn Parser::parse_struct_decl(self : Parser, depth : Int32) -> @ast.StructDecl {
  ignore(self.consume(Struct, "预期 'struct'"))
  let name_tok = if self.check(Identifier) {
    self.advance()
  } else {
    let cur = self.current()
    {
      ty: Identifier,
      text: "__anon_struct_\{self.pos}",
      loc: { line: cur.loc.line, column: cur.loc.column, file_id: 0, },
      byte_off: -1,
      real_line: -1,
    }
  }
  // 审阅 P2-6（2026-10-07）：`struct S;` 前向声明——tag 后直接 ; 跳过
  // body（同 parse_union_decl；Clang 合法）。#145（2026-10-18）：置
  // is_forward 位——前向≠零字段完整定义（旧形态进 structs 表后：
  // ①后续完整定义误报 E3002 重复；②前向直接声明变量静默放行）
  if self.check(Semicolon) {
    let loc = @source.SourceLoc::new(name_tok.loc.line, name_tok.loc.column)
    ignore(self.advance())
    self.parsed_aggregates.push((name_tok.text, false, []))
    return { loc, name: name_tok.text, fields: [], is_forward: true, }
  }
  let decl = self.parse_struct_body(
    name_tok.text,
    @source.SourceLoc::new(name_tok.loc.line, name_tok.loc.column),
    depth,
  )
  // issue #7（2026-10-06）：body 后声明器（`struct S {...} s;`）在此静默
  // 停——顶层 dispatch 的 parse_aggregate_trailing_globals 接手
  if self.check(Semicolon) {
    ignore(self.advance())
  }
  if self.is_cpp_mode && !decl.name.has_prefix("__anon_struct_") {
    self.typedef_names.set(decl.name, @ast.Type::struct_type(decl.name))
  }
  decl
}

///|
fn Parser::parse_union_decl(self : Parser, depth : Int32) -> @ast.StructDecl {
  ignore(self.consume(Union, "预期 'union'"))
  let name_tok = if self.check(Identifier) {
    self.advance()
  } else {
    let cur = self.current()
    {
      ty: Identifier,
      text: "__anon_union_\{self.pos}",
      loc: { line: cur.loc.line, column: cur.loc.column, file_id: 0, },
      byte_off: -1,
      real_line: -1,
    }
  }
  // 审阅 P2-6（2026-10-07）：`union U;` 前向声明——tag 后直接 ; 时
  // 跳过 body 解析（Clang 合法）；parse_union_decl 尾部的 Semicolon
  // 条件消费兼容此形态。#145：置 is_forward 位（struct 面同款）
  if self.check(Semicolon) {
    let loc = @source.SourceLoc::new(name_tok.loc.line, name_tok.loc.column)
    ignore(self.advance()) // 消费前向声明的 ;
    self.parsed_aggregates.push((name_tok.text, true, []))
    return { loc, name: name_tok.text, fields: [], is_forward: true, }
  }
  let decl = self.parse_struct_body(
    name_tok.text,
    @source.SourceLoc::new(name_tok.loc.line, name_tok.loc.column),
    depth,
    is_union=true,
  )
  // 同 parse_struct_decl（issue #7 顶层声明器形态）
  if self.check(Semicolon) {
    ignore(self.advance())
  }
  decl
}

// =========================================================================
// C++ Class Declaration (Phase 31)
// =========================================================================

///|
fn Parser::parse_class_decl(self : Parser, depth : Int32) -> @ast.ClassDecl {
  self.parse_class_decl_inner(false, depth)
}

///|
fn Parser::parse_class_decl_inner(
  self : Parser,
  is_struct : Bool,
  depth : Int32,
) -> @ast.ClassDecl {
  let loc = self.cur_loc()
  if is_struct {
    ignore(self.consume(Struct, "预期 'struct'"))
  } else {
    ignore(self.consume(Class, "预期 'class'"))
  }
  let short_name = self.consume(Identifier, "预期类名").text
  let name = if self.current_class.is_empty() {
    short_name
  } else {
    let mut full = ""
    let mut first = true
    for c in self.current_class {
      if first {
        full = c
        first = false
      } else {
        full = full + "__" + c
      }
    }
    full + "__" + short_name
  }
  self.current_class.push(name)
  let mut base : String? = None
  if self.match_token(Colon) {
    // 支持 ': public Base'（public 可选）
    if self.check(Public) || self.check(Private) || self.check(Protected) {
      ignore(self.advance())
    }
    base = Some(self.consume(Identifier, "预期基类名").text)
  }
  ignore(self.consume(LBrace, "预期 '{'"))
  let members : Array[@ast.ClassMember] = []
  // struct 默认 public，class 默认 private
  let mut current_access : @ast.AccessSpec = if is_struct {
    @ast.AccessSpec::Public
  } else {
    @ast.AccessSpec::Private
  }
  while !self.check(RBrace) && !self.is_at_end() {
    // 访问说明符
    if self.check(Public) || self.check(Private) || self.check(Protected) {
      let access = match self.current().ty {
        Public => @ast.AccessSpec::Public
        Private => @ast.AccessSpec::Private
        _ => @ast.AccessSpec::Protected
      }
      ignore(self.advance())
      ignore(self.consume(Colon, "访问说明符后预期 ':'"))
      current_access = access
      continue
    }
    // 跳过 inline / virtual / explicit / static 修饰符
    let mut is_virtual = false
    let mut is_explicit = false
    let mut is_static = false
    while true {
      if self.check(Inline) || self.check(Virtual) || self.check(Explicit) {
        if self.check(Virtual) {
          is_virtual = true
        }
        if self.check(Explicit) {
          is_explicit = true
        }
        ignore(self.advance())
      } else if self.is_cpp_mode && self.is_static_token() {
        is_static = true
        ignore(self.advance())
      } else {
        break
      }
    }
    // 嵌套 struct / class / union / enum
    if self.check(Struct) {
      let decl = self.parse_struct_decl(depth)
      members.push(@ast.ClassMember::NestedStruct(decl, current_access))
      continue
    }
    if self.is_cpp_mode && self.check(Class) {
      let decl = self.parse_class_decl(depth)
      members.push(@ast.ClassMember::NestedClass(decl, current_access))
      continue
    }
    if self.check(Union) {
      let decl = self.parse_union_decl(depth)
      members.push(@ast.ClassMember::NestedStruct(decl, current_access))
      continue
    }
    // 析构函数 ~Name()
    if self.check(BitNot) &&
      self.peek(1).ty == Identifier &&
      self.peek(2).ty == LParen {
      ignore(self.advance()) // ~
      let _dtor_name = self.advance().text
      ignore(_dtor_name)
      ignore(self.consume(LParen, "预期 '('"))
      ignore(self.consume(RParen, "预期 ')'"))
      let body : @ast.Stmt? = if self.check(LBrace) {
        Some(self.parse_statement(depth))
      } else {
        ignore(self.consume(Semicolon, "析构函数声明后预期 ';'"))
        None
      }
      members.push(
        @ast.ClassMember::Destructor(body, current_access, is_virtual),
      )
      continue
    }
    // 构造函数检查（无返回类型）。嵌套类可用短名定义构造。
    let ctor_name_matches = self.check(Identifier) &&
      (self.current().text == name || self.current().text == short_name) &&
      self.peek(1).ty == LParen
    if ctor_name_matches {
      ignore(self.advance()) // class name
      ignore(self.consume(LParen, "预期 '('"))
      let pl = self.parse_param_list(depth)
      ignore(self.consume(RParen, "预期 ')'"))
      let init_list = self.parse_ctor_init_list(depth)
      let body : @ast.Stmt? = if self.check(LBrace) {
        let block = self.parse_statement(depth)
        merge_ctor_init_into_body(init_list, Some(block))
      } else {
        ignore(self.consume(Semicolon, "构造函数声明后预期 ';'"))
        None
      }
      members.push(
        @ast.ClassMember::Constructor(
          pl.0,
          body,
          false,
          current_access,
          is_explicit,
        ),
      )
      continue
    }
    // 构造函数 / 方法 / 字段 需要类型前瞻
    if !self.is_type_token() && !self.check(Identifier) {
      // 未知内容，报错并跳过
      let cur = self.current()
      self.errors.push({
        message: "类成员声明中预期类型或方法名，找到: \{cur.text}",
        line: cur.loc.line,
        column: cur.loc.column,
        code: @diag.ErrorCode::E2005_ExpectedSemicolon.code(),
      })
      ignore(self.advance())
      continue
    }
    let checkpoint = self.save()
    let _member_base_type = self.parse_base_type(depth)
    ignore(_member_base_type)
    let lookahead = self.look_ahead_skip_stars()
    if lookahead < self.tokens.length() &&
      self.tokens[lookahead].ty == Identifier &&
      lookahead + 1 < self.tokens.length() &&
      self.tokens[lookahead + 1].ty == LParen {
      // 方法或构造函数
      self.restore(checkpoint)
      let ret_type = self.parse_base_type(depth)
      let mut ptr_depth = 0
      while self.match_token(Star) {
        ptr_depth += 1
      }
      let mut final_ret = ret_type
      for _ in 0..<ptr_depth {
        final_ret = @ast.Type::pointer_to(final_ret)
      }
      // C++ 引用 / 右值引用返回类型
      if self.is_cpp_mode {
        if self.match_token(Ampersand) {
          let is_const = self.match_token(Const)
          final_ret = @ast.Type::Reference(final_ret, is_const)
        } else if self.match_token(AndAnd) {
          final_ret = @ast.Type::RValueRef(final_ret)
        }
      }
      let method_name = self.advance().text
      ignore(self.consume(LParen, "预期 '('"))
      let pl = self.parse_param_list(depth)
      ignore(self.consume(RParen, "预期 ')'"))
      // 检查 const（仅对方法有效）
      let is_const = self.match_token(Const)
      // 检查 override
      if self.check(Override) {
        ignore(self.advance())
      }
      let is_ctor_like = method_name == name &&
        ptr_depth == 0 &&
        (match final_ret {
          Void(_) | Int(_, _) => true
          _ => false
        })
      if is_ctor_like {
        // 构造函数（简化：与类同名且无返回类型修饰）
        let init_list = self.parse_ctor_init_list(depth)
        let body : @ast.Stmt? = if self.check(LBrace) {
          let block = self.parse_statement(depth)
          merge_ctor_init_into_body(init_list, Some(block))
        } else {
          ignore(self.consume(Semicolon, "构造函数声明后预期 ';'"))
          None
        }
        members.push(
          @ast.ClassMember::Constructor(
            pl.0,
            body,
            false,
            current_access,
            is_explicit,
          ),
        )
      } else {
        let body : @ast.Stmt? = if self.check(LBrace) {
          Some(self.parse_statement(depth))
        } else {
          ignore(self.consume(Semicolon, "方法声明后预期 ';'"))
          None
        }
        members.push(
          @ast.ClassMember::Method(
            method_name,
            final_ret,
            pl.0,
            body,
            is_virtual,
            current_access,
            is_static,
            is_const,
          ),
        )
      }
    } else {
      // 字段声明（支持逗号分隔多字段，如 `int head, tail;`）
      self.restore(checkpoint)
      let field_type = self.parse_base_type(depth)
      let d = self.parse_declarator(field_type, depth)
      members.push(@ast.ClassMember::Field(d.1, d.0, current_access, is_static))
      while self.match_token(Comma) {
        let ex = self.parse_declarator(field_type, depth)
        members.push(
          @ast.ClassMember::Field(ex.1, ex.0, current_access, is_static),
        )
      }
      ignore(self.consume(Semicolon, "字段声明后预期 ';'"))
    }
  }
  ignore(self.consume(RBrace, "预期 '}'"))
  ignore(self.consume(Semicolon, "类声明后预期 ';'"))
  ignore(self.current_class.pop())
  { loc, name, base, members, vtable: None, }
}

// =========================================================================
// C++ Template Declaration (Phase 31)
// =========================================================================

///|
/// 判断当前 `template` 开头是否为显式实例化声明：
/// `template class Name<args>;`（无模板参数列表）。
fn Parser::is_template_explicit_instantiation(self : Parser) -> Bool {
  let mut i = self.pos
  if i >= self.tokens.length() || self.tokens[i].ty != Template {
    return false
  }
  i += 1
  if i >= self.tokens.length() ||
    (self.tokens[i].ty != Class && self.tokens[i].ty != Struct) {
    return false
  }
  i += 1
  if i >= self.tokens.length() || self.tokens[i].ty != Identifier {
    return false
  }
  i += 1
  if i >= self.tokens.length() || self.tokens[i].ty != Lt {
    return false
  }
  i += 1
  let mut depth = 1
  while i < self.tokens.length() && depth > 0 {
    match self.tokens[i].ty {
      Lt => depth += 1
      Gt => {
        depth -= 1
        if depth == 0 {
          break
        }
      }
      _ => ()
    }
    i += 1
  }
  if depth != 0 {
    return false
  }
  i + 1 < self.tokens.length() && self.tokens[i + 1].ty == Semicolon
}

///|
fn Parser::parse_template_instantiation(
  self : Parser,
  depth : Int32,
) -> @ast.TemplateInstantiation {
  let loc = self.cur_loc()
  ignore(self.consume(Template, "预期 'template'"))
  ignore(self.consume(Class, "预期 'class'"))
  let base = self.consume(Identifier, "预期模板类名").text
  ignore(self.consume(Lt, "预期 '<'"))
  let args : Array[@ast.TemplateArg] = []
  while !self.check(Gt) && !self.is_at_end() {
    let arg = if self.is_type_token() {
      @ast.TemplateArg::TArg(self.parse_base_type(depth))
    } else {
      @ast.TemplateArg::TExpr(self.parse_template_arg_expr(depth))
    }
    args.push(arg)
    if !self.match_token(Comma) {
      break
    }
  }
  ignore(self.consume(Gt, "预期 '>'"))
  ignore(self.consume(Semicolon, "预期 ';'"))
  { loc, base, args, }
}

///|
fn Parser::parse_template_decl(
  self : Parser,
  depth : Int32,
) -> @ast.TemplateDecl {
  let loc = self.cur_loc()
  ignore(self.consume(Template, "预期 'template'"))
  ignore(self.consume(Lt, "预期 '<'"))
  let params : Array[@ast.TemplateParam] = []
  while !self.check(Gt) && !self.is_at_end() {
    if self.check(Typename) || self.check(Class) {
      // 类型模板参数：typename T / class T
      ignore(self.advance())
      let param_name = self.consume(Identifier, "预期模板参数名").text
      params.push(@ast.TemplateParam::TypeParam(param_name, loc))
      // 将模板参数注册为类型名，使其在函数/类体中可被识别
      //（Class 类型占位，TypeChecker 单态化时识别模板参数）
      self.typedef_names.set(param_name, @ast.Type::Class(param_name, false))
    } else if self.is_type_token() {
      // 非类型模板参数：int N, unsigned M, ...
      let ty = self.parse_base_type(depth)
      let param_name = self.consume(Identifier, "预期模板参数名").text
      params.push(@ast.TemplateParam::NonType(param_name, ty, loc))
    } else {
      let cur = self.current()
      self.errors.push({
        message: "预期 'typename'、'class' 或类型名",
        line: cur.loc.line,
        column: cur.loc.column,
        code: @diag.ErrorCode::E1006_UnsupportedFeature.code(),
      })
      break
    }
    if !self.match_token(Comma) {
      break
    }
  }
  ignore(self.consume(Gt, "预期 '>'"))
  // 模板后面跟着函数、类或结构体声明
  let decl = if self.check(Class) || self.check(Struct) {
    // 在进入类体前就把类模板名加入 template_names，使类体内
    // `unique_ptr<T>&` 自引用参数正确解析为 TemplateId
    let is_struct = self.check(Struct)
    let checkpoint = self.save()
    ignore(self.advance()) // class / struct
    let class_name = if self.check(Identifier) {
      self.advance().text
    } else {
      ""
    }
    self.restore(checkpoint) // 回退到 class/struct 关键字
    if class_name != "" {
      self.template_names.insert(class_name)
    }
    let class_decl = if is_struct {
      let cd = self.parse_class_decl_inner(true, depth)
      self.template_names.insert(cd.name)
      cd
    } else {
      let cd = self.parse_class_decl(depth)
      self.template_names.insert(cd.name)
      cd
    }
    @ast.Templateable::TClass(class_decl)
  } else {
    // C++ 允许 template<class T> static void foo(...)
    let mut is_template_static = false
    if self.is_cpp_mode && self.is_static_token() {
      is_template_static = true
      ignore(self.advance()) // consume 'static'
    }
    @ast.Templateable::TFunc(
      self.parse_func_decl(is_template_static, false, depth),
    )
  }
  { loc, params, decl, }
}

///|
/// `typedef struct|union [名] { ... } 别名...;` 定义别名（M03-A2 处方
/// 2026-11-02，#433 第二批：is_union~ 泛化——旧只收 struct，
/// `typedef union TAG{...} alias;` 落 TypedefPlain 后 Union 臂丢 tag
/// 炸穿 E2005×3+E3042×2，clang rc=0；处方③「dispatch 认 typedef union
/// 后复用本函数并传 is_union」——dispatch 前瞻已补 Union 同判）。
fn Parser::parse_typedef_struct_decl(
  self : Parser,
  program : @ast.ProgramNode,
  depth : Int32,
  is_union~ : Bool = false,
) -> Unit {
  let cur = self.current()
  let loc = @source.SourceLoc::new(cur.loc.line, cur.loc.column)
  ignore(self.advance()) // typedef
  ignore(self.advance()) // struct | union
  let name = if self.check(Identifier) {
    self.advance().text
  } else if is_union {
    "__anon_union_\{self.pos}"
  } else {
    "__anon_struct_\{self.pos}"
  }
  let decl = self.parse_struct_body(name, loc, depth, is_union~)
  // 病 65（2026-10-13）：typedef 多声明器——`typedef struct Node{…} Node,
  // *NodePtr;` 链表教学高频习语；旧只吃单标识符（decl.mbt:622 同族）。
  // 收窄面：Identifier 与 `*`Identifier 两形态循环（数组/函数指针 typedef
  // 另案）；struct 名与别名同名合法（typedef struct Node{…} Node——
  // tag 命名空间独立）。
  let mut expect_more = true
  while expect_more {
    let is_ptr = self.match_token(Star)
    let alias_tok = self.consume(Identifier, "typedef 后预期标识符名称")
    let base_ty = if is_union {
      @ast.Type::union_type(name)
    } else {
      @ast.Type::struct_type(name)
    }
    let alias_ty = if is_ptr { @ast.Type::pointer_to(base_ty) } else { base_ty }
    self.declare_typedef(
      alias_tok.text,
      alias_ty,
      @source.SourceLoc::new(alias_tok.loc.line, alias_tok.loc.column),
    )
    if self.match_token(Comma) {
      continue
    }
    expect_more = false
  }
  ignore(self.consume(Semicolon, "typedef 后预期 ';'"))
  if is_union {
    // union 布局语义——灌 program.unions 非 structs（与 parse_union_decl /
    // anonymous_unions 消费通道一致；snapshot_unions_table 只收 is_union 条目）
    program.unions.push(decl)
  } else {
    program.structs.push(decl)
  }
}

///|
fn Parser::parse_typedef_enum_decl(
  self : Parser,
  program : @ast.ProgramNode,
  depth : Int32,
) -> Unit {
  let cur0 = self.current()
  let loc = @source.SourceLoc::new(cur0.loc.line, cur0.loc.column)
  ignore(self.advance()) // typedef
  ignore(self.advance()) // enum
  let mut enum_name = ""
  if self.check(Identifier) {
    enum_name = self.current().text
    ignore(self.advance())
  }
  // C23 enum : T 底层类型：枚举成员与类型名都按 T 处理
  let mut underlying = @ast.Type::int()
  if self.match_token(Colon) {
    underlying = self.parse_base_type(depth)
    match underlying {
      Int(_, _) | Char(_, _) | LongLong(_, _) => ()
      _ => {
        self.errors.push({
          message: "enum 底层类型必须是整数类型（int / char / long long 及其 unsigned 变体）",
          line: loc.line,
          column: loc.column,
          code: @diag.ErrorCode::E1006_UnsupportedFeature.code(),
        })
        underlying = @ast.Type::int()
      }
    }
  }
  ignore(self.consume(LBrace, "enum 后预期 '{'"))
  // #182 D-4：enum tag 重复定义查重（核心形态——typedef enum 走
  // parse_typedef_enum_decl 的同款调用，共用 enum_tags 符号面）
  self.check_enum_tag_dup(enum_name, loc)
  let mut next_value : Int64 = 0
  while !self.check(RBrace) && !self.is_at_end() {
    let member_tok = self.consume(Identifier, "enum 成员预期标识符")
    if self.match_token(Assign) {
      let val_expr = self.parse_assign(depth)
      // F-P0-3：非裸字面量初始化器经编译期常量求值
      match
        eval_enum_const(
          val_expr,
          structs_table=self.snapshot_structs_table(),
          unions_table=self.snapshot_unions_table(),
          var_types=self.snapshot_var_types(),
          enum_vals=self.enum_const_values,
        ) {
        Some(v) => next_value = v
        None =>
          self.errors.push({
            message: "enum 初始化器必须是编译期整数常量（支持负数与四则/位运算）",
            line: member_tok.loc.line,
            column: member_tok.loc.column,
            code: @diag.ErrorCode::E1006_UnsupportedFeature.code(),
          })
      }
    }
    push_enum_member_global(program, loc, member_tok, next_value, underlying)
    // #78：枚举常量入表（const_int_of/eval_enum_const 的 Ident 叶子折叠）
    self.enum_const_values.set(member_tok.text, next_value)
    next_value += 1
    if !self.match_token(Comma) {
      break
    }
  }
  ignore(self.consume(RBrace, "enum 成员后预期 '}'"))
  let alias_tok = self.consume(Identifier, "typedef 后预期标识符名称")
  ignore(self.consume(Semicolon, "typedef 后预期 ';'"))
  self.declare_typedef(
    alias_tok.text,
    @ast.Type::int(),
    @source.SourceLoc::new(alias_tok.loc.line, alias_tok.loc.column),
  )
  if enum_name != "" {
    self.typedef_names.set(enum_name, underlying)
  }
}

///|
/// enum 成员落全局（E1：成员常量超 i32（enum Big : long long）按
/// LongLiteral 存储——parse_typedef_enum_decl 与 parse_enum_decl 共用）。
fn push_enum_member_global(
  program : @ast.ProgramNode,
  loc : @source.SourceLoc,
  member_tok : @token.Token,
  next_value : Int64,
  underlying : @ast.Type,
) -> Unit {
  let in_i32 = next_value >= -2147483648 && next_value <= 2147483647
  let init : @ast.Expr = if in_i32 {
    @ast.Expr::Literal(
      @util.i64_to_i32_bits(next_value),
      @source.SourceLoc::new(member_tok.loc.line, member_tok.loc.column),
      @ast.Type::int(),
    )
  } else {
    @ast.Expr::LongLiteral(
      next_value,
      @source.SourceLoc::new(member_tok.loc.line, member_tok.loc.column),
      @ast.Type::long_long(),
    )
  }
  program.globals.push({
    ..Default::default(),
    loc,
    ty: if in_i32 {
      @ast.Type::int()
    } else {
      underlying
    },
    name: member_tok.text,
    init: Some(init),
  })
}

///|
fn Parser::parse_func_decl(
  self : Parser,
  is_static : Bool,
  is_extern : Bool,
  depth : Int32,
) -> @ast.FuncDecl {
  let base_type = self.parse_base_type(depth)
  // #77（2026-10-13）：限定符循环吞到的交错存储类 static 收割（幂等——
  // parse_global_var_or_func 已收割合并传入时，此处 re-parse 再置位）
  let is_static = is_static || self.take_pending_static()
  ignore(self.take_pending_auto())
  let mut ret_type = base_type
  while self.match_token(Star) {
    ret_type = @ast.Type::pointer_to(ret_type)
  }
  if self.is_cpp_mode {
    if self.match_token(Ampersand) {
      let is_const = self.match_token(Const)
      ret_type = @ast.Type::Reference(ret_type, is_const)
    } else if self.match_token(AndAnd) {
      ret_type = @ast.Type::RValueRef(ret_type)
    }
  }
  let name_tok = self.consume(Identifier, "预期函数名称")
  let mut func_name = name_tok.text
  // C++ 类外成员函数定义: Bar::set → Bar__set（模板形参仅消耗 token）
  if self.is_cpp_mode {
    if self.check(Lt) {
      // 消耗可选的模板实参列表，例如 Box<T>::set 中的 <T>
      ignore(self.advance()) // '<'
      while !self.check(Gt) && !self.is_at_end() {
        ignore(self.parse_base_type(depth))
        if !self.match_token(Comma) {
          break
        }
      }
      ignore(self.consume(Gt, "预期 '>'"))
    }
    if self.match_token(ColonColon) {
      let method_tok = self.consume(Identifier, "预期方法名")
      if method_tok.text == func_name {
        // 构造函数类外定义: Counter::Counter() { ... }
        func_name = @names.ctor_def_name(func_name)
        ret_type = @ast.Type::void_type()
      } else {
        func_name = "\{func_name}__\{method_tok.text}"
      }
    }
  }
  ignore(self.consume(LParen, "预期 '('"))
  let pl = self.parse_param_list(depth)
  ignore(self.consume(RParen, "预期 ')'"))
  if self.is_cpp_mode {
    ignore(self.match_token(Const))
  }
  let body : @ast.Stmt? = if self.check(LBrace) {
    Some(self.parse_block(depth))
  } else {
    ignore(self.consume(Semicolon, "函数声明后预期 ';' 或 '{'"))
    None
  }
  {
    ..Default::default(),
    loc: @source.SourceLoc::new(name_tok.loc.line, name_tok.loc.column),
    return_type: ret_type,
    name: func_name,
    params: pl.0,
    body,
    is_static,
    is_extern,
    is_variadic: pl.1,
  }
}

///|
/// #154（2026-10-18）：typedef 名重定义注册收口——C23 §6.7p3 同名
/// typedef 仅当指向同一类型才合法；type_eq 判等，不同类型报
/// E3077_TypedefRedefTypeMismatch（clang "typedef redefinition with
/// different type" / gcc "conflicting types"）。报错后仍登记新类型
/// （不登记会钉死旧类型——#150 extern 冲突对抗批同款教训）。
/// 仅挂 typedef 声明语句的产名点；enum/struct tag 注册（tag 命名
/// 空间，C 里与 typedef 名空间独立）与 C++ 面（cpp.mbt）不走此口。
fn Parser::declare_typedef(
  self : Parser,
  name : String,
  ty : @ast.Type,
  loc : @source.SourceLoc,
) -> Unit {
  match self.typedef_names.get(name) {
    Some(old) =>
      if !self.builtin_typedefs.contains(name) && !@ast.type_eq(old, ty) {
        self.errors.push({
          message: "typedef '\{name}' 重定义为不同类型（旧 '\{old.to_c_string()}'，新 '\{ty.to_c_string()}'）——C 要求同名 typedef 指向同一类型",
          line: loc.line,
          column: loc.column,
          code: @diag.ErrorCode::E3077_TypedefRedefTypeMismatch.code(),
        })
      }
    None => ()
  }
  self.typedef_names.set(name, ty)
}

///|
fn Parser::parse_typedef(self : Parser, depth : Int32) -> Unit {
  let cur = self.current()
  let loc = @source.SourceLoc::new(cur.loc.line, cur.loc.column)
  ignore(self.advance())
  let base_type = self.parse_base_type(depth)
  let d = self.parse_declarator(base_type, depth)
  ignore(self.consume(Semicolon, "typedef 后预期 ';'"))
  self.declare_typedef(d.1, d.0, loc)
}

///|
fn Parser::parse_enum_decl(
  self : Parser,
  program : @ast.ProgramNode,
  depth : Int32,
) -> Unit {
  let (enum_name, underlying) = self.parse_enum_core(depth)
  // #15 顶层形状（2026-10-06）：`enum [T] {...} var;` body 后声明器组 →
  // 全局变量（类型 = 底层类型）
  if self.check(Semicolon) {
    ignore(self.advance())
  } else if !self.is_at_end() && !self.check(RBrace) {
    while true {
      let d = self.parse_declarator(underlying, depth)
      // PR #282 审阅 P2-1（2026-10-23）：enum 自带孪生 trailing 循环——
      // 此前恒 init:None 且不消费 '='（`enum {A,B} e = B;` 报 E2005，
      // #278 只修了 aggregate 侧孪生实现）。init 解析与
      // parse_aggregate_trailing_globals / parse_global_var_or_func 同款
      //（'{' → init_list / 否则 assign），loc 口径同步：初始化器末 token，
      // 无初始化时落名字 token
      let init = if self.match_token(Assign) {
        if self.check(LBrace) {
          Some(self.parse_init_list(depth))
        } else {
          Some(self.parse_assign(depth))
        }
      } else {
        None
      }
      let prev = self.previous()
      let gloc = @source.SourceLoc::new(prev.loc.line, prev.loc.column)
      program.globals.push({
        ..Default::default(),
        loc: gloc,
        ty: d.0,
        name: d.1,
        init,
      })
      if !self.match_token(Comma) {
        break
      }
    }
    ignore(self.consume(Semicolon, "enum 声明后预期 ';'"))
  }
  if enum_name != "" {
    self.typedef_names.set(enum_name, underlying)
  }
}

///|
/// enum 声明主体（tag + 可选底层类型 + 成员常量注册；不含收尾——
/// #15 拆出：顶层形态与 struct 成员嵌套形态共用）。返回 (tag, 底层
/// 类型)。常量注册经 program_sink（parse_program 注入）。
fn Parser::parse_enum_core(self : Parser, depth : Int32) -> (String, @ast.Type) {
  let cur0 = self.current()
  let loc = @source.SourceLoc::new(cur0.loc.line, cur0.loc.column)
  ignore(self.advance())
  let mut enum_name = ""
  if self.check(Identifier) {
    enum_name = self.current().text
    ignore(self.advance())
  }
  // C23 enum : T 底层类型：枚举成员与类型名都按 T 处理
  let mut underlying = @ast.Type::int()
  if self.match_token(Colon) {
    underlying = self.parse_base_type(depth)
    match underlying {
      Int(_, _) | Char(_, _) | LongLong(_, _) => ()
      _ => {
        self.errors.push({
          message: "enum 底层类型必须是整数类型（int / char / long long 及其 unsigned 变体）",
          line: loc.line,
          column: loc.column,
          code: @diag.ErrorCode::E1006_UnsupportedFeature.code(),
        })
        underlying = @ast.Type::int()
      }
    }
  }
  ignore(self.consume(LBrace, "enum 后预期 '{'"))
  // #182 D-4：enum tag 重复定义查重（parse_enum_core 真身——parse_enum_decl
  // 与 typedef enum 两路径的共用核心；enum_tags 是 Rollback 符号面）
  self.check_enum_tag_dup(enum_name, loc)
  let mut next_value : Int64 = 0
  while !self.check(RBrace) && !self.is_at_end() {
    let member_tok = self.consume(Identifier, "enum 成员预期标识符")
    if self.match_token(Assign) {
      let val_expr = self.parse_assign(depth)
      match
        eval_enum_const(
          val_expr,
          structs_table=self.snapshot_structs_table(),
          unions_table=self.snapshot_unions_table(),
          var_types=self.snapshot_var_types(),
          enum_vals=self.enum_const_values,
        ) {
        Some(v) => next_value = v
        None =>
          self.errors.push({
            message: "enum 初始化器必须是编译期整数常量（支持负数与四则/位运算）",
            line: member_tok.loc.line,
            column: member_tok.loc.column,
            code: @diag.ErrorCode::E1006_UnsupportedFeature.code(),
          })
      }
    }
    match self.program_sink {
      Some(prog) =>
        push_enum_member_global(prog, loc, member_tok, next_value, underlying)
      None => ()
    }
    // #78：枚举常量入表（与 parse_typedef_enum_decl 同步——表跟符号走，
    // 与成员是否落全局无关）
    self.enum_const_values.set(member_tok.text, next_value)
    next_value += 1
    if !self.match_token(Comma) {
      break
    }
  }
  ignore(self.consume(RBrace, "enum 成员后预期 '}'"))
  (enum_name, underlying)
}

///|
/// F-P0-3：enum 初始化器的编译期常量求值。
/// 支持整数字面量、一元负号/按位取反/逻辑非、四则与位运算、比较的常量
/// 折叠、sizeof（内建类型精确求值——空 struct/class 表，struct 布局
/// 参与常量求值属子集边界返回 None）。
///
/// checked 语义（U1#9）：MoonBit Int/Int64 静默回绕（`1 << 1000 = 256`
/// 实测），与 Rust debug panic / release UB 同危险——溢出显式返回 None
/// 走"非常量表达式"诊断。除零为 MoonBit 运行时 trap，常量求值器显式
/// 零检查。
///
/// F2 修复（显式栈迭代化，J14 纪律）：此前对 Expr 树递归求值且无护栏，
/// ≥1200 项常量链在 parse 期折叠时栈溢出崩溃（Rust 同款递归约 5000 项
/// 才崩——oracle 侧同族缺陷已入差异台账）。迭代版求值序与递归版等价：
/// Binary 先左后右、任一子表达式非常量即整体 None（strict 短路）。
priv enum EnumEvalFrame {
  E(@ast.Expr)
  AppU(@ast.UnaryOp)
  AppB(@ast.BinaryOp)
}

///|
fn apply_unary_const(op : @ast.UnaryOp, v : Int64) -> Int64? {
  match op {
    // U1#9：取负 checked——Int64::MIN 取负回绕成自身，溢出 None
    @ast.UnaryOp::Neg => if v == I64_MIN { None } else { Some(-v) }
    // 审阅 P1②（#71，2026-10-11）：一元 + 常量恒等（enum { A = +5 } 此前
    // E1006 假阳性——病 39 的常量求值族漏连坐）
    @ast.UnaryOp::Pos => Some(v)
    @ast.UnaryOp::BitNot => Some(v.lnot())
    @ast.UnaryOp::Not => if v == 0 { Some(1) } else { Some(0) }
    _ => None
  }
}

///|
fn apply_binary_const(op : @ast.BinaryOp, a : Int64, b : Int64) -> Int64? {
  match op {
    @ast.BinaryOp::Add => checked_add64(a, b)
    @ast.BinaryOp::Sub => checked_sub64(a, b)
    @ast.BinaryOp::Mul => checked_mul64(a, b)
    @ast.BinaryOp::Div =>
      if b == 0 || (a == I64_MIN && b == -1) {
        None
      } else {
        Some(a / b)
      }
    @ast.BinaryOp::Mod =>
      if b == 0 || (a == I64_MIN && b == -1) {
        None
      } else {
        Some(a % b)
      }
    // U1#9：移位 checked——仅查移位量（Rust checked_shl 语义：b ≥ 64
    // 或负移位非法 None；左移丢位不算溢出）
    @ast.BinaryOp::Shl =>
      if b < 0 || b >= 64 {
        None
      } else {
        Some(a << b.to_int())
      }
    @ast.BinaryOp::Shr =>
      if b < 0 || b >= 64 {
        None
      } else {
        Some(a >> b.to_int())
      }
    @ast.BinaryOp::BitAnd => Some(a & b)
    @ast.BinaryOp::BitOr => Some(a | b)
    @ast.BinaryOp::BitXor => Some(a ^ b)
    @ast.BinaryOp::Eq => if a == b { Some(1) } else { Some(0) }
    @ast.BinaryOp::Ne => if a != b { Some(1) } else { Some(0) }
    @ast.BinaryOp::Lt => if a < b { Some(1) } else { Some(0) }
    @ast.BinaryOp::Le => if a <= b { Some(1) } else { Some(0) }
    @ast.BinaryOp::Gt => if a > b { Some(1) } else { Some(0) }
    @ast.BinaryOp::Ge => if a >= b { Some(1) } else { Some(0) }
    _ => None
  }
}

///|
fn eval_enum_const(
  expr : @ast.Expr,
  structs_table~ : Map[String, Array[@ast.StructField]] = Map([]),
  unions_table~ : Map[String, Array[@ast.StructField]] = Map([]),
  var_types~ : Map[String, @ast.Type] = Map([]),
  enum_vals~ : Map[String, Int64] = Map([]),
) -> Int64? {
  // 显式栈后序求值：E(表达式) 展开、App*(算子) 消费值栈；叶子直接
  // 产值入 vals。压栈逆序保证弹序 = 左操作数、右操作数、算子（Rust
  // 递归版 a?/b? 序）。
  let st : Array[EnumEvalFrame] = [E(expr)]
  let vals : Array[Int64] = []
  while st.length() > 0 {
    match st.pop() {
      None => break
      Some(AppU(op)) => {
        let v = match vals.pop() {
          Some(v) => v
          None => return None
        }
        match apply_unary_const(op, v) {
          Some(r) => vals.push(r)
          None => return None
        }
      }
      Some(AppB(op)) => {
        let b = match vals.pop() {
          Some(v) => v
          None => return None
        }
        let a = match vals.pop() {
          Some(v) => v
          None => return None
        }
        match apply_binary_const(op, a, b) {
          Some(r) => vals.push(r)
          None => return None
        }
      }
      Some(E(e)) =>
        match e {
          Literal(value, _, _) => vals.push(value.to_int64())
          LongLiteral(value, _, _) => vals.push(value)
          // #78（2026-10-13）：枚举常量引用（C11 §6.4.4.3 整型常量表达式）
          // ——`enum { A = 5, B = A + 1 }` 引用前成员；clang/gcc 同收
          Identifier(name, _, _) =>
            match enum_vals.get(name) {
              Some(v) => vals.push(v)
              None => return None
            }
          // E3：static_assert 的 sizeof（教学最高频用法）
          // issue #13 销案（2026-10-06）：sizeof(聚合) 折叠用真实表
          //（parse 期已解析聚合——旧空表致 sizeof(struct P) 恒 None →
          // static_assert E1006 假阳性；数组 sizeof 由 compute_type_size
          // 的 Array 臂自然覆盖）
          // issue #13 数组形态：sizeof(表达式)（Identifier——查变量类型表
          ///折叠尺寸；全局/局部声明点已收口）
          Sizeof(None, Some(Identifier(name, _, _)), _, _) =>
            match var_types.get(name) {
              Some(t) => {
                let empty_cls : Map[String, Int32] = Map([])
                let sz = @ast.compute_type_size(
                  t, structs_table, unions_table, empty_cls,
                )
                if sz > 0 {
                  vals.push(sz.to_int64())
                } else {
                  return None
                }
              }
              None => return None
            }
          Sizeof(Some(t), _, _, _) => {
            let empty_cls : Map[String, Int32] = Map([])
            let sz = @ast.compute_type_size(
              t, structs_table, unions_table, empty_cls,
            )
            if sz > 0 {
              vals.push(sz.to_int64())
            } else {
              return None
            }
          }
          Unary(op, operand, _, _) => {
            st.push(AppU(op))
            st.push(E(operand))
          }
          Binary(op, left, right, _, _) => {
            st.push(AppB(op))
            st.push(E(right))
            st.push(E(left))
          }
          // 病 66（2026-10-13）：三目常量折叠（cond/a/b 全常量——
          // `A = 1 ? 2 : 3` 形态；条件单独求值后选支续折叠）
          Ternary(cond, then_e, else_e, _, _) =>
            match
              eval_enum_const(
                cond,
                structs_table~,
                unions_table~,
                var_types~,
                enum_vals~,
              ) {
              Some(c) => st.push(E(if c != 0 { then_e } else { else_e }))
              None => return None
            }
          // 病 66（审阅 P1-c② 2026-10-14 修正）：浮点**必须经 cast**进入
          // enum 域——`(int)4.0` 合法（剥壳后就地向零截断），裸 `A=4.5`
          // 落 _ => None 报 E1006（clang "integer constant expression"
          // error；旧 FloatLiteral 独立叶让裸浮点也静默收下=误收）。
          Cast(inner, _, _, _) =>
            match inner {
              FloatLiteral(v, _, _) => {
                let t = v.trunc()
                if t >= -9223372036854775808.0 && t <= 9223372036854775807.0 {
                  vals.push(t.to_int64())
                } else {
                  return None
                }
              }
              _ => st.push(E(inner))
            }
          _ => return None
        }
    }
  }
  // 栈空时值栈应恰余一个结果（帧/值配对失衡即内部错误——保守 None）
  match vals.pop() {
    Some(v) => if vals.length() == 0 { Some(v) } else { None }
    None => None
  }
}

///|
const I64_MIN : Int64 = -9223372036854775807 - 1

///|
/// checked 四则（Int64 静默回绕 → 溢出 None；Rust checked_add 同构）
fn checked_add64(a : Int64, b : Int64) -> Int64? {
  let r = a + b
  // 回绕判定：结果符号与操作数相悖
  if (a > 0 && b > 0 && r < 0) || (a < 0 && b < 0 && r >= 0) {
    None
  } else {
    Some(r)
  }
}

///|
fn checked_sub64(a : Int64, b : Int64) -> Int64? {
  // a - b 溢出仅当 b 为 MIN（减 MIN = 加 MAX+1）
  if b == I64_MIN {
    if a >= 0 {
      None
    } else {
      Some(a - b)
    }
  } else {
    checked_add64(a, -b)
  }
}

///|
fn checked_mul64(a : Int64, b : Int64) -> Int64? {
  if a == 0 || b == 0 {
    return Some(0)
  }
  // MIN 特判先行：MIN×1 = MIN 合法；MIN×(-1) 回绕（数学 2^63 不可表示）；
  // 其余含 MIN 的乘积 |结果| > MAX 全溢出。特判同时防 r/b 的 MIN/-1 trap
  if a == I64_MIN || b == I64_MIN {
    if (a == I64_MIN && b == 1) || (a == 1 && b == I64_MIN) {
      return Some(I64_MIN)
    }
    return None
  }
  let r = a * b
  // 回绕判定：除回去不一致即溢出（r / b != a）
  if r / b != a {
    None
  } else {
    Some(r)
  }
}

///|
/// #182 D-4（2026-10-19，C11 §6.7.2.3p3 约束）：enum tag 重复定义查重
//——clang "redefinition of 'E'" / gcc "redeclaration of 'enum E'"。
// parse_enum_core 与 parse_typedef_enum_decl 两形态共用（enum_tags 是
// Rollback 符号面之一，试探路径一致回滚）；匿名 enum（tag 空）不查。
fn Parser::check_enum_tag_dup(
  self : Parser,
  enum_name : String,
  loc : @source.SourceLoc,
) -> Unit {
  if enum_name == "" {
    return
  }
  if self.enum_tags.contains(enum_name) {
    self.errors.push({
      message: "枚举 '\{enum_name}' 重复定义——同名 enum 只能定义一次（enum 无前向声明形态，重复 tag 即重定义）",
      line: loc.line,
      column: loc.column,
      code: @diag.ErrorCode::E3002_StructRedeclared.code(),
    })
  } else {
    self.enum_tags.insert(enum_name)
  }
}
