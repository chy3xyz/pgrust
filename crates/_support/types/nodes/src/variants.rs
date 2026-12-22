// Central single-source registry of node type <-> `NodeTag` mappings.
//
// `NodeVariant::TAG` and `PlanVariant` back the audited boundary in
// `Node::as_variant`, `Node::as_plan`, and `Node::with_mut`: a tag match
// proves the pointee is `NodeRep<T>` and (for plan nodes) that `T` starts
// with a `Plan`. Both traits are sealed (see `node_tree::sealed`) so
// downstream crates cannot add or retag implementations; this module is the
// only place that implements them for the node structs, and the test-only
// tables generated below let tests assert tag/type uniqueness and agreement
// between the `PlanVariant` list and `is_plan_tag`.
#![allow(non_snake_case)]

use crate::node_tree::NodeVariant;
use crate::plannodes::PlanVariant;
use crate::tags::NodeTag;

use crate::parsenodes::*;
use crate::plannodes::*;
use crate::primnodes::*;
use crate::rawnodes::*;

macro_rules! node_variant {
    ($ty:ident => $tag:ident) => {
        impl<'mcx> NodeVariant<'mcx> for $ty {
            const TAG: NodeTag = NodeTag::$tag;
        }
        impl crate::node_tree::sealed::NodeVariantSealed for $ty {}
    };
    ($ty:ident<'mcx> => $tag:ident) => {
        impl<'mcx> NodeVariant<'mcx> for $ty<'mcx> {
            const TAG: NodeTag = NodeTag::$tag;
        }
        impl<'mcx> crate::node_tree::sealed::NodeVariantSealed for $ty<'mcx> {}
    };
}

macro_rules! define_lifetime_node_variants {
    ($( $ty:ident => $tag:ident ),+ $(,)?) => {
        $( node_variant!($ty<'mcx> => $tag); )+
        #[cfg(test)]
        pub(crate) const LIFETIME_NODE_VARIANTS: &[(&str, NodeTag)] = &[
            $( (stringify!($ty), NodeTag::$tag) ),+
        ];
    };
}

macro_rules! define_value_node_variants {
    ($( $ty:ident => $tag:ident ),+ $(,)?) => {
        $( node_variant!($ty => $tag); )+
        #[cfg(test)]
        pub(crate) const VALUE_NODE_VARIANTS: &[(&str, NodeTag)] = &[
            $( (stringify!($ty), NodeTag::$tag) ),+
        ];
    };
}

#[cfg(test)]
pub(crate) fn node_variants() -> impl Iterator<Item = (&'static str, NodeTag)> {
    LIFETIME_NODE_VARIANTS
        .iter()
        .chain(VALUE_NODE_VARIANTS.iter())
        .copied()
}

// Tag/type pairing mirrors the PostgreSQL node headers (vendor/*.h).
define_lifetime_node_variants! {
Query => T_Query,
SetOperationStmt => T_SetOperationStmt,
RangeTblEntry => T_RangeTblEntry,
RangeTblFunction => T_RangeTblFunction,
TableSampleClause => T_TableSampleClause,
RTEPermissionInfo => T_RTEPermissionInfo,
GroupingSet => T_GroupingSet,
WindowClause => T_WindowClause,
TransactionStmt => T_TransactionStmt,
DefElem => T_DefElem,
CopyStmt => T_CopyStmt,
FunctionParameter => T_FunctionParameter,
ReturnStmt => T_ReturnStmt,
CreateFunctionStmt => T_CreateFunctionStmt,
ObjectWithArgs => T_ObjectWithArgs,
AlterFunctionStmt => T_AlterFunctionStmt,
AlterOwnerStmt => T_AlterOwnerStmt,
AlterCollationStmt => T_AlterCollationStmt,
AlterDomainStmt => T_AlterDomainStmt,
AlterObjectDependsStmt => T_AlterObjectDependsStmt,
AlterObjectSchemaStmt => T_AlterObjectSchemaStmt,
AlterSystemStmt => T_AlterSystemStmt,
VariableSetStmt => T_VariableSetStmt,
RoleSpec => T_RoleSpec,
GrantStmt => T_GrantStmt,
AccessPriv => T_AccessPriv,
AlterDefaultPrivilegesStmt => T_AlterDefaultPrivilegesStmt,
GrantRoleStmt => T_GrantRoleStmt,
CreateRoleStmt => T_CreateRoleStmt,
AlterRoleStmt => T_AlterRoleStmt,
AlterRoleSetStmt => T_AlterRoleSetStmt,
DropRoleStmt => T_DropRoleStmt,
DropOwnedStmt => T_DropOwnedStmt,
ReassignOwnedStmt => T_ReassignOwnedStmt,
VariableShowStmt => T_VariableShowStmt,
DoStmt => T_DoStmt,
ExplainStmt => T_ExplainStmt,
PrepareStmt => T_PrepareStmt,
ExecuteStmt => T_ExecuteStmt,
FetchStmt => T_FetchStmt,
DeclareCursorStmt => T_DeclareCursorStmt,
ClosePortalStmt => T_ClosePortalStmt,
NotifyStmt => T_NotifyStmt,
ListenStmt => T_ListenStmt,
UnlistenStmt => T_UnlistenStmt,
LoadStmt => T_LoadStmt,
LockStmt => T_LockStmt,
InlineCodeBlock => T_InlineCodeBlock,
DeallocateStmt => T_DeallocateStmt,
DropStmt => T_DropStmt,
TruncateStmt => T_TruncateStmt,
CreateSchemaStmt => T_CreateSchemaStmt,
CommentStmt => T_CommentStmt,
SecLabelStmt => T_SecLabelStmt,
DefineStmt => T_DefineStmt,
CreateOpClassStmt => T_CreateOpClassStmt,
CreateOpClassItem => T_CreateOpClassItem,
CreateOpFamilyStmt => T_CreateOpFamilyStmt,
AlterOpFamilyStmt => T_AlterOpFamilyStmt,
AlterOperatorStmt => T_AlterOperatorStmt,
CreateAmStmt => T_CreateAmStmt,
CreateCastStmt => T_CreateCastStmt,
CreateTransformStmt => T_CreateTransformStmt,
CreateEventTrigStmt => T_CreateEventTrigStmt,
AlterEventTrigStmt => T_AlterEventTrigStmt,
CreatedbStmt => T_CreatedbStmt,
DropdbStmt => T_DropdbStmt,
AlterDatabaseStmt => T_AlterDatabaseStmt,
AlterDatabaseRefreshCollStmt => T_AlterDatabaseRefreshCollStmt,
AlterDatabaseSetStmt => T_AlterDatabaseSetStmt,
CreateTableSpaceStmt => T_CreateTableSpaceStmt,
DropTableSpaceStmt => T_DropTableSpaceStmt,
AlterTableSpaceOptionsStmt => T_AlterTableSpaceOptionsStmt,
AlterTableStmt => T_AlterTableStmt,
AlterTableMoveAllStmt => T_AlterTableMoveAllStmt,
AlterTableCmd => T_AlterTableCmd,
RenameStmt => T_RenameStmt,
ATAlterConstraint => T_ATAlterConstraint,
ReplicaIdentityStmt => T_ReplicaIdentityStmt,
WithClause => T_WithClause,
CommonTableExpr => T_CommonTableExpr,
CTESearchClause => T_CTESearchClause,
CTECycleClause => T_CTECycleClause,
VacuumStmt => T_VacuumStmt,
CreateConversionStmt => T_CreateConversionStmt,
CreatePLangStmt => T_CreatePLangStmt,
ClusterStmt => T_ClusterStmt,
ReindexStmt => T_ReindexStmt,
VacuumRelation => T_VacuumRelation,
WithCheckOption => T_WithCheckOption,
CreatePolicyStmt => T_CreatePolicyStmt,
AlterPolicyStmt => T_AlterPolicyStmt,
PublicationTable => T_PublicationTable,
PublicationObjSpec => T_PublicationObjSpec,
CreatePublicationStmt => T_CreatePublicationStmt,
AlterPublicationStmt => T_AlterPublicationStmt,
CreateSubscriptionStmt => T_CreateSubscriptionStmt,
AlterSubscriptionStmt => T_AlterSubscriptionStmt,
DropSubscriptionStmt => T_DropSubscriptionStmt,
PlannedStmt => T_PlannedStmt,
Result => T_Result,
ProjectSet => T_ProjectSet,
SeqScan => T_SeqScan,
SampleScan => T_SampleScan,
TidScan => T_TidScan,
TidRangeScan => T_TidRangeScan,
IndexScan => T_IndexScan,
IndexOnlyScan => T_IndexOnlyScan,
BitmapAnd => T_BitmapAnd,
BitmapOr => T_BitmapOr,
BitmapIndexScan => T_BitmapIndexScan,
BitmapHeapScan => T_BitmapHeapScan,
Append => T_Append,
MergeAppend => T_MergeAppend,
Gather => T_Gather,
GatherMerge => T_GatherMerge,
PartitionPruneInfo => T_PartitionPruneInfo,
PartitionedRelPruneInfo => T_PartitionedRelPruneInfo,
PartitionPruneStepOp => T_PartitionPruneStepOp,
PartitionPruneStepCombine => T_PartitionPruneStepCombine,
AppendRelInfo => T_AppendRelInfo,
SubqueryScan => T_SubqueryScan,
SetOp => T_SetOp,
FunctionScan => T_FunctionScan,
TableFuncScan => T_TableFuncScan,
CteScan => T_CteScan,
NamedTuplestoreScan => T_NamedTuplestoreScan,
WorkTableScan => T_WorkTableScan,
RecursiveUnion => T_RecursiveUnion,
ValuesScan => T_ValuesScan,
ForeignScan => T_ForeignScan,
Sort => T_Sort,
IncrementalSort => T_IncrementalSort,
Group => T_Group,
Unique => T_Unique,
Agg => T_Agg,
WindowAgg => T_WindowAgg,
ModifyTable => T_ModifyTable,
Limit => T_Limit,
NestLoop => T_NestLoop,
NestLoopParam => T_NestLoopParam,
MergeJoin => T_MergeJoin,
HashJoin => T_HashJoin,
Hash => T_Hash,
Material => T_Material,
Memoize => T_Memoize,
LockRows => T_LockRows,
Alias => T_Alias,
RangeVar => T_RangeVar,
Var => T_Var,
CollateClause => T_CollateClause,
Aggref => T_Aggref,
GroupingFunc => T_GroupingFunc,
FieldStore => T_FieldStore,
RowCompareExpr => T_RowCompareExpr,
RowExpr => T_RowExpr,
WindowFunc => T_WindowFunc,
WindowFuncRunCondition => T_WindowFuncRunCondition,
JsonReturning => T_JsonReturning,
JsonValueExpr => T_JsonValueExpr,
JsonConstructorExpr => T_JsonConstructorExpr,
JsonIsPredicate => T_JsonIsPredicate,
JsonBehavior => T_JsonBehavior,
JsonExpr => T_JsonExpr,
TargetEntry => T_TargetEntry,
FromExpr => T_FromExpr,
CurrentOfExpr => T_CurrentOfExpr,
JoinExpr => T_JoinExpr,
OpExpr => T_OpExpr,
ScalarArrayOpExpr => T_ScalarArrayOpExpr,
ArrayExpr => T_ArrayExpr,
FuncExpr => T_FuncExpr,
NamedArgExpr => T_NamedArgExpr,
SubscriptingRef => T_SubscriptingRef,
RelabelType => T_RelabelType,
ReturningExpr => T_ReturningExpr,
FieldSelect => T_FieldSelect,
CoerceViaIO => T_CoerceViaIO,
ArrayCoerceExpr => T_ArrayCoerceExpr,
ConvertRowtypeExpr => T_ConvertRowtypeExpr,
CoerceToDomain => T_CoerceToDomain,
BoolExpr => T_BoolExpr,
NullTest => T_NullTest,
BooleanTest => T_BooleanTest,
DistinctExpr => T_DistinctExpr,
NullIfExpr => T_NullIfExpr,
CaseExpr => T_CaseExpr,
CaseWhen => T_CaseWhen,
CoalesceExpr => T_CoalesceExpr,
MinMaxExpr => T_MinMaxExpr,
XmlExpr => T_XmlExpr,
JsonTablePath => T_JsonTablePath,
JsonTablePathScan => T_JsonTablePathScan,
JsonTableSiblingJoin => T_JsonTableSiblingJoin,
TableFunc => T_TableFunc,
SubLink => T_SubLink,
CollateExpr => T_CollateExpr,
SubPlan => T_SubPlan,
PlaceHolderVar => T_PlaceHolderVar,
AlternativeSubPlan => T_AlternativeSubPlan,
InferenceElem => T_InferenceElem,
OnConflictExpr => T_OnConflictExpr,
MergeAction => T_MergeAction,
CallStmt => T_CallStmt,
RawStmt => T_RawStmt,
PLAssignStmt => T_PLAssignStmt,
CompositeTypeStmt => T_CompositeTypeStmt,
AlterTSDictionaryStmt => T_AlterTSDictionaryStmt,
AlterTSConfigurationStmt => T_AlterTSConfigurationStmt,
CreateDomainStmt => T_CreateDomainStmt,
CreateEnumStmt => T_CreateEnumStmt,
CreateRangeStmt => T_CreateRangeStmt,
AlterTypeStmt => T_AlterTypeStmt,
AlterEnumStmt => T_AlterEnumStmt,
SelectStmt => T_SelectStmt,
IntoClause => T_IntoClause,
CreateTableAsStmt => T_CreateTableAsStmt,
RefreshMatViewStmt => T_RefreshMatViewStmt,
InsertStmt => T_InsertStmt,
ReturningOption => T_ReturningOption,
ReturningClause => T_ReturningClause,
MergeStmt => T_MergeStmt,
MergeWhenClause => T_MergeWhenClause,
OnConflictClause => T_OnConflictClause,
InferClause => T_InferClause,
DeleteStmt => T_DeleteStmt,
UpdateStmt => T_UpdateStmt,
ResTarget => T_ResTarget,
A_Expr => T_A_Expr,
A_Const => T_A_Const,
ColumnRef => T_ColumnRef,
A_Indices => T_A_Indices,
A_Indirection => T_A_Indirection,
A_ArrayExpr => T_A_ArrayExpr,
MultiAssignRef => T_MultiAssignRef,
SortBy => T_SortBy,
WindowDef => T_WindowDef,
FuncCall => T_FuncCall,
RangeSubselect => T_RangeSubselect,
RangeFunction => T_RangeFunction,
RangeTableSample => T_RangeTableSample,
RangeTableFunc => T_RangeTableFunc,
RangeTableFuncCol => T_RangeTableFuncCol,
XmlSerialize => T_XmlSerialize,
TypeName => T_TypeName,
TypeCast => T_TypeCast,
CreateStmt => T_CreateStmt,
ViewStmt => T_ViewStmt,
RuleStmt => T_RuleStmt,
ColumnDef => T_ColumnDef,
Constraint => T_Constraint,
IndexElem => T_IndexElem,
IndexStmt => T_IndexStmt,
TableLikeClause => T_TableLikeClause,
LockingClause => T_LockingClause,
CreateSeqStmt => T_CreateSeqStmt,
AlterSeqStmt => T_AlterSeqStmt,
PartitionElem => T_PartitionElem,
PartitionSpec => T_PartitionSpec,
PartitionBoundSpec => T_PartitionBoundSpec,
PartitionRangeDatum => T_PartitionRangeDatum,
PartitionCmd => T_PartitionCmd,
CreateStatsStmt => T_CreateStatsStmt,
StatsElem => T_StatsElem,
AlterStatsStmt => T_AlterStatsStmt,
CreateTrigStmt => T_CreateTrigStmt,
TriggerTransition => T_TriggerTransition,
ConstraintsSetStmt => T_ConstraintsSetStmt,
CreateExtensionStmt => T_CreateExtensionStmt,
AlterExtensionStmt => T_AlterExtensionStmt,
AlterExtensionContentsStmt => T_AlterExtensionContentsStmt,
JsonOutput => T_JsonOutput,
JsonArgument => T_JsonArgument,
JsonFuncExpr => T_JsonFuncExpr,
JsonTablePathSpec => T_JsonTablePathSpec,
JsonTable => T_JsonTable,
JsonTableColumn => T_JsonTableColumn,
JsonKeyValue => T_JsonKeyValue,
JsonParseExpr => T_JsonParseExpr,
JsonScalarExpr => T_JsonScalarExpr,
JsonSerializeExpr => T_JsonSerializeExpr,
JsonObjectConstructor => T_JsonObjectConstructor,
JsonArrayConstructor => T_JsonArrayConstructor,
JsonArrayQueryConstructor => T_JsonArrayQueryConstructor,
JsonAggConstructor => T_JsonAggConstructor,
JsonObjectAgg => T_JsonObjectAgg,
JsonArrayAgg => T_JsonArrayAgg,
CreateFdwStmt => T_CreateFdwStmt,
AlterFdwStmt => T_AlterFdwStmt,
CreateForeignServerStmt => T_CreateForeignServerStmt,
AlterForeignServerStmt => T_AlterForeignServerStmt,
CreateForeignTableStmt => T_CreateForeignTableStmt,
CreateUserMappingStmt => T_CreateUserMappingStmt,
AlterUserMappingStmt => T_AlterUserMappingStmt,
DropUserMappingStmt => T_DropUserMappingStmt,
ImportForeignSchemaStmt => T_ImportForeignSchemaStmt,}

define_value_node_variants! {
NextValueExpr => T_NextValueExpr,
SortGroupClause => T_SortGroupClause,
DiscardStmt => T_DiscardStmt,
CheckPointStmt => T_CheckPointStmt,
RowMarkClause => T_RowMarkClause,
PlanInvalItem => T_PlanInvalItem,
PlanRowMark => T_PlanRowMark,
Const => T_Const,
Param => T_Param,
MergeSupportFunc => T_MergeSupportFunc,
JsonFormat => T_JsonFormat,
RangeTblRef => T_RangeTblRef,
SetToDefault => T_SetToDefault,
CoerceToDomainValue => T_CoerceToDomainValue,
CaseTestExpr => T_CaseTestExpr,
SQLValueFunction => T_SQLValueFunction,
ParamRef => T_ParamRef,
A_Star => T_A_Star,}

macro_rules! define_plan_variants {
    ($( $ty:ident => $tag:ident ),+ $(,)?) => {
        $(
            impl<'mcx> PlanVariant<'mcx> for $ty<'mcx> {}
            impl<'mcx> crate::node_tree::sealed::PlanVariantSealed for $ty<'mcx> {}
        )+
        #[inline]
        pub(crate) fn is_plan_tag(tag: NodeTag) -> bool {
            matches!(tag, $( NodeTag::$tag )|+)
        }
        #[cfg(test)]
        pub(crate) const PLAN_VARIANTS: &[(&str, NodeTag)] = &[
            $( (stringify!($ty), NodeTag::$tag) ),+
        ];
    };
}

// Every plan node is `repr(C)` with `Plan` (directly or via `Scan`/`Join`/
// `Sort`) at offset 0; the `offset_of!` assertions in `plannodes.rs` pin
// each prefix and this list drives `is_plan_tag` so the two cannot drift.
define_plan_variants! {
Result => T_Result,
ProjectSet => T_ProjectSet,
SeqScan => T_SeqScan,
SampleScan => T_SampleScan,
TidScan => T_TidScan,
TidRangeScan => T_TidRangeScan,
IndexScan => T_IndexScan,
IndexOnlyScan => T_IndexOnlyScan,
BitmapAnd => T_BitmapAnd,
BitmapOr => T_BitmapOr,
BitmapIndexScan => T_BitmapIndexScan,
BitmapHeapScan => T_BitmapHeapScan,
Append => T_Append,
MergeAppend => T_MergeAppend,
Gather => T_Gather,
GatherMerge => T_GatherMerge,
SubqueryScan => T_SubqueryScan,
SetOp => T_SetOp,
FunctionScan => T_FunctionScan,
TableFuncScan => T_TableFuncScan,
CteScan => T_CteScan,
NamedTuplestoreScan => T_NamedTuplestoreScan,
WorkTableScan => T_WorkTableScan,
RecursiveUnion => T_RecursiveUnion,
ValuesScan => T_ValuesScan,
ForeignScan => T_ForeignScan,
Sort => T_Sort,
IncrementalSort => T_IncrementalSort,
Group => T_Group,
Unique => T_Unique,
WindowAgg => T_WindowAgg,
Agg => T_Agg,
ModifyTable => T_ModifyTable,
Limit => T_Limit,
NestLoop => T_NestLoop,
MergeJoin => T_MergeJoin,
HashJoin => T_HashJoin,
Hash => T_Hash,
Material => T_Material,
Memoize => T_Memoize,
LockRows => T_LockRows,}
