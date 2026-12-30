//! The house-required JavaScript subset AST for `jawnjs` (A4.6).
//!
//! This is the ES2017+ core the compatibility corpus and JawnOS page scripts
//! need: literals (including template and regex literals), functions,
//! objects/arrays (with getter/setter and method-shorthand members), control
//! flow, exceptions, `new`, `typeof`, bitwise/shift operators, classes with
//! fields/methods, async/await, generators, labeled statements and
//! literal/assignment syntax. `Map`/`Set`/`RegExp`/`Symbol`/`WeakMap` and
//! `BigInt` are runtime built-ins; class/async/await syntax gaps were closed
//! in job slices 00000052, 00000071 and 00000074; modules remain a later slice.

use std::sync::Arc;

/// A literal value in source.
#[derive(Debug, Clone, PartialEq)]
pub enum Lit {
    Num(f64),
    Str(String),
    Bool(bool),
    Null,
    /// A BigInt literal (`10n`), stored as its decimal digits (job 00000074).
    BigInt(String),
}

/// A piece of a template literal: literal text or an interpolated expression.
#[derive(Debug, Clone, PartialEq)]
pub enum TemplatePart {
    Str(String),
    Expr(Box<Expr>),
}

/// One member of an object literal.
#[derive(Debug, Clone, PartialEq)]
pub enum ObjectEntry {
    Property(String, Expr),
    /// A computed property name: `{ [expr]: value }` (job 00000070).
    ComputedProperty(Expr, Expr),
    /// A computed method: `{ [expr]() {} }` (job 00000238).
    ComputedMethod(Expr, Expr),
    Getter(String, Expr),
    Setter(String, Expr),
    /// Computed getter/setter: `{ get [expr]() {} }` (job 00000238).
    ComputedGetter(Expr, Expr),
    ComputedSetter(Expr, Expr),
    Spread(Expr),
}

/// A member access property: `obj.foo` or `obj[expr]`.
#[derive(Debug, Clone, PartialEq)]
pub enum MemberProp {
    Named(String),
    Computed(Box<Expr>),
}

/// Binary operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinOp {
    Add,
    Sub,
    Mul,
    Div,
    Rem,
    /// `**` exponentiation (job 00000070).
    Exp,
    Eq,
    StrictEq,
    Ne,
    StrictNe,
    Lt,
    Le,
    Gt,
    Ge,
    BitAnd,
    BitOr,
    BitXor,
    Shl,
    Shr,
    UShr,
    In,
    InstanceOf,
}

/// Short-circuit logical operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogOp {
    And,
    Or,
    Nullish,
}

/// Unary operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnaryOp {
    Neg,
    Plus,
    Not,
    BitNot,
    Typeof,
    Void,
    Delete,
}

/// Assignment operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AssignOp {
    Set,
    Add,
    Sub,
    Mul,
    Div,
    Rem,
    /// `**=` exponentiation assignment (job 00000070).
    Exp,
    BitAnd,
    BitOr,
    BitXor,
    Shl,
    Shr,
    UShr,
    /// Logical assignment short-circuit operators (job 00000238).
    Or,
    And,
    Nullish,
}

/// `++`/`--` update operators.
    /// A binding pattern for destructuring declarations and loops.
#[derive(Debug, Clone, PartialEq)]
pub enum Pattern {
    Ident(String),
    /// An elided array slot: `[, a]` / `[a, , b]` (job 00000892).
    Hole,
    /// A rest element in a pattern: `[...rest]`, `{ a, ...rest }`.
    Rest(Box<Pattern>),
    /// An element with a default: `[a = 1]`, `{ a = 1 }`.
    Default(Box<Pattern>, Box<Expr>),
    Array(Vec<Pattern>),
    Object(Vec<(String, Pattern)>),
}

/// One function parameter: a name, a default value, a rest parameter, or a
/// destructuring pattern with an optional default.
#[derive(Debug, Clone, PartialEq)]
pub enum Param {
    Name(String),
    Default(String, Expr),
    Rest(String),
    Pattern(Pattern, Option<Expr>),
}

/// The body of an arrow function: a single expression or a block.
#[derive(Debug, Clone, PartialEq)]
pub enum ArrowBody {
    Expr(Box<Expr>),
    Block(Arc<Vec<Stmt>>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UpdateOp {
    Increment,
    Decrement,
}

/// An expression node.
#[derive(Debug, Clone, PartialEq)]
pub enum Expr {
    Lit(Lit),
    Template(Vec<TemplatePart>),
    Regex { pattern: String, flags: String },
    Ident(String),
    This,
    Super,
    Array(Vec<Expr>),
    Object(Vec<ObjectEntry>),
    Spread(Box<Expr>),
    Function {
        name: Option<String>,
        params: Arc<Vec<Param>>,
        body: Arc<Vec<Stmt>>,
        is_async: bool,
        generator: bool,
    },
    Arrow {
        params: Arc<Vec<Param>>,
        body: ArrowBody,
        is_async: bool,
    },
    /// `await expr` inside an async function (job 00000052).
    Await(Box<Expr>),
    /// `yield expr` inside a generator method/function (job 00000071).
    Yield(Option<Box<Expr>>),
    /// `yield* expr` delegating to an inner iterator (job 00000261).
    YieldStar(Box<Expr>),
    /// A class expression (job 00000071).
    Class {
        name: Option<String>,
        super_class: Option<Box<Expr>>,
        methods: Vec<ClassMethod>,
        fields: Vec<ClassField>,
    },
    Call {
        callee: Box<Expr>,
        args: Vec<Expr>,
        new: bool,
    },
    Member {
        object: Box<Expr>,
        prop: MemberProp,
    },
    /// Optional member access: `obj?.foo` / `obj?.[key]` (job 00000070).
    OptionalMember {
        object: Box<Expr>,
        prop: MemberProp,
    },
    /// Optional call: `fn?.(args)` (job 00000070).
    OptionalCall {
        callee: Box<Expr>,
        args: Vec<Expr>,
    },
    /// Dynamic `import(expr)` (job 00000053).
    DynamicImport(Box<Expr>),
    Unary {
        op: UnaryOp,
        expr: Box<Expr>,
        prefix: bool,
    },
    Binary {
        op: BinOp,
        left: Box<Expr>,
        right: Box<Expr>,
    },
    Logical {
        op: LogOp,
        left: Box<Expr>,
        right: Box<Expr>,
    },
    Assign {
        op: AssignOp,
        target: Box<Expr>,
        value: Box<Expr>,
    },
    Update {
        op: UpdateOp,
        target: Box<Expr>,
        prefix: bool,
    },
    Conditional {
        test: Box<Expr>,
        then: Box<Expr>,
        els: Box<Expr>,
    },
    Sequence(Vec<Expr>),
}

/// `var`/`let`/`const` declaration kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VarKind {
    Var,
    Let,
    Const,
}

/// The init of a `for` loop.
#[derive(Debug, Clone, PartialEq)]
pub enum ForInit {
    Var(VarKind, Vec<(String, Option<Expr>)>),
    Expr(Expr),
}

/// Whether a `for...in` or `for...of` loop walks keys or values.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ForEachKind {
    In,
    Of,
    /// `for await...of`: awaits each async iterator step (job 00000263).
    OfAwait,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClassMethodKind {
    Constructor,
    Method,
    Getter,
    Setter,
}

/// One method member of a class body.
#[derive(Debug, Clone, PartialEq)]
pub struct ClassMethod {
    pub name: String,
    /// Computed member name `[expr]`: evaluated once when the class is defined
    /// (job 00000892); `name` is then empty.
    pub computed: Option<Expr>,
    pub kind: ClassMethodKind,
    pub is_static: bool,
    pub is_async: bool,
    pub generator: bool,
    pub params: Vec<Param>,
    pub body: Vec<Stmt>,
}

/// One instance or static field of a class body (job 00000071).
#[derive(Debug, Clone, PartialEq)]
pub struct ClassField {
    pub name: String,
    /// Computed member name `[expr]`: evaluated once when the class is defined
    /// (job 00000892); `name` is then empty.
    pub computed: Option<Expr>,
    pub is_static: bool,
    pub init: Option<Expr>,
}

/// One `case` (or `default`) arm of a `switch` statement.
#[derive(Debug, Clone, PartialEq)]
pub struct SwitchCase {
    /// The case label; `None` is `default`.
    pub test: Option<Expr>,
    pub body: Vec<Stmt>,
}

/// A statement node.
#[derive(Debug, Clone, PartialEq)]
pub enum Stmt {
    Empty,
    Block(Vec<Stmt>),
    Var(VarKind, Vec<(String, Option<Expr>)>),
    Function {
        name: String,
        params: Arc<Vec<Param>>,
        body: Arc<Vec<Stmt>>,
        is_async: bool,
        generator: bool,
    },
    Class {
        name: String,
        super_class: Option<Expr>,
        methods: Vec<ClassMethod>,
        fields: Vec<ClassField>,
    },
    /// `import ... from "source"` (job 00000053).
    Import {
        source: String,
        default_binding: Option<String>,
        namespace: Option<String>,
        /// (imported name, local name)
        named: Vec<(String, String)>,
    },
    /// `export <declaration>` exporting `names` (local, exported).
    ExportDecl {
        decl: Box<Stmt>,
        names: Vec<(String, String)>,
    },
    /// `export { a as b }` (source None) or `export { a as b } from "source"`.
    ExportNamed {
        source: Option<String>,
        entries: Vec<(String, String)>,
    },
    /// `export * from "source"` / `export * as ns from "source"`.
    ExportAll {
        source: String,
        namespace: Option<String>,
    },
    /// `export default <expr>`.
    ExportDefaultExpr(Expr),
    /// `export default function/class ...`.
    ExportDefaultDecl(Box<Stmt>),
    Expr(Expr),
    Return(Option<Expr>),
    If {
        test: Expr,
        then: Box<Stmt>,
        els: Option<Box<Stmt>>,
    },
    While {
        test: Expr,
        body: Box<Stmt>,
    },
    DoWhile {
        body: Box<Stmt>,
        test: Expr,
    },
    For {
        init: Option<ForInit>,
        test: Option<Expr>,
        update: Option<Expr>,
        body: Box<Stmt>,
    },
    Switch {
        test: Expr,
        cases: Vec<SwitchCase>,
    },
    ForEach {
        kind: ForEachKind,
        decl: Option<VarKind>,
        target: Pattern,
        iterable: Expr,
        body: Box<Stmt>,
    },
    Destructure {
        kind: VarKind,
        pattern: Pattern,
        init: Expr,
    },
    Break,
    Continue,
    /// A labeled statement: `label: stmt` (job 00000071).
    Label(String, Box<Stmt>),
    Throw(Expr),
    Try {
        body: Vec<Stmt>,
        catch: Option<(Option<String>, Vec<Stmt>)>,
        finally: Option<Vec<Stmt>>,
    },
}

/// A parsed program.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Program {
    pub body: Vec<Stmt>,
}
