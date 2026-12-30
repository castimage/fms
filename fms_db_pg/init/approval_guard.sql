-- 审批与职责分离的数据库约束
-- 报销、预算和流程引擎的字段冻结、操作人来源、审批权限与状态机由数据库校验；
-- 在初始化末尾加载，确保受控状态机与软删出口在基础对象之后生效。

SET ROLE fms_admin;

-- 报销审批人、付款人只取会话身份，留痕列不从应用请求体写入
ALTER TABLE expense.reimbursements
    ADD COLUMN IF NOT EXISTS reviewed_by uuid REFERENCES um.users(id);
ALTER TABLE expense.reimbursements
    ADD COLUMN IF NOT EXISTS reviewed_at timestamptz;
ALTER TABLE expense.reimbursements
    ADD COLUMN IF NOT EXISTS paid_by uuid REFERENCES um.users(id);
ALTER TABLE expense.reimbursements
    ADD COLUMN IF NOT EXISTS paid_at timestamptz;

-- 预算调整单创建人由所属计划创建人回填，用于职责分离
ALTER TABLE budget.budget_adjustments
    ADD COLUMN IF NOT EXISTS created_by uuid REFERENCES um.users(id);
UPDATE budget.budget_adjustments a
   SET created_by = p.created_by
  FROM budget.budget_plans p
 WHERE a.plan_id = p.id
   AND a.created_by IS NULL;

-- 报销单状态机插入仅草稿，同状态只允许草稿业务字段，全部状态迁移校验会话权限与职责分离
CREATE OR REPLACE FUNCTION expense.fn_reimburse_status_check()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = expense, pg_catalog
AS $$
DECLARE
    v_uid   uuid := auth.current_uid();
    v_maint boolean := session_user IN ('fms_admin', 'postgres');
    v_cnt   bigint;
    v_sum   numeric;
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF v_maint THEN
            RETURN NEW;
        END IF;
        IF NEW.status <> 'DRAFT' OR NEW.reviewed_by IS NOT NULL OR NEW.reviewed_at IS NOT NULL
           OR NEW.paid_by IS NOT NULL OR NEW.paid_at IS NOT NULL
           OR NEW.wf_instance_id IS NOT NULL OR NEW.voucher_id IS NOT NULL THEN
            RAISE EXCEPTION '报销单仅允许以草稿创建，关联审批流与凭证由受控状态迁移写入'
                USING ERRCODE = 'P0001';
        END IF;
        PERFORM auth.require_permission('expense.reimbursement.create');
        IF v_uid IS NULL OR v_uid IS DISTINCT FROM NEW.applicant_id
           OR v_uid IS DISTINCT FROM NEW.created_by THEN
            RAISE EXCEPTION '报销单申请人及创建人必须为当前会话用户'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;

    -- 已过账后整行冻结，仅受控冲销允许改状态；软删同样被冻结
    IF OLD.status IN ('POSTED', 'REVERSED') THEN
        IF NOT (OLD.status = 'POSTED' AND NEW.status = 'REVERSED') THEN
            RAISE EXCEPTION '报销单已 %，禁止修改（仅允许已过账转已冲销）', OLD.status
                USING ERRCODE = 'P0001';
        END IF;
        IF (to_jsonb(NEW) - 'status' - 'updated_at')
           IS DISTINCT FROM (to_jsonb(OLD) - 'status' - 'updated_at') THEN
            RAISE EXCEPTION '报销单冲销只允许变更状态列，本次一并改动了其它字段，拒绝'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('expense.reimbursement.reverse');
            IF v_uid IS NULL OR v_uid = OLD.applicant_id THEN
                RAISE EXCEPTION '报销单冲销职责分离失败'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM gl.vouchers v
                        WHERE v.id = NEW.voucher_id AND v.status = 'REVERSED'
                          AND v.company_id = NEW.company_id
                          AND v.source_type = 'EXPENSE' AND v.source_id = NEW.id
                          AND v.deleted_at IS NULL) THEN
            RAISE EXCEPTION '报销单冲销前须先在总账冲销其凭证'
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;

    -- 同状态更新时草稿可改业务字段并绑定审批实例，已提交固定且仅可回填匹配的审批实例
    IF NEW.status = OLD.status THEN
        IF OLD.status = 'DRAFT' THEN
            IF (to_jsonb(NEW) - ARRAY['title','amount','currency','dept_id',
                                       'wf_instance_id','deleted_at','updated_at']::text[])
               IS DISTINCT FROM
               (to_jsonb(OLD) - ARRAY['title','amount','currency','dept_id',
                                       'wf_instance_id','deleted_at','updated_at']::text[]) THEN
                RAISE EXCEPTION '草稿报销单仅允许修改标题、金额、币种、部门或绑定审批实例'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NOT v_maint THEN
                PERFORM auth.require_permission('expense.reimbursement.update');
                IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.applicant_id THEN
                    RAISE EXCEPTION '仅申请人可修改草稿报销单'
                        USING ERRCODE = '42501';
                END IF;
            END IF;
        ELSIF OLD.status = 'SUBMITTED' AND NEW.wf_instance_id IS DISTINCT FROM OLD.wf_instance_id THEN
            IF (to_jsonb(NEW) - ARRAY['wf_instance_id','updated_at']::text[])
               IS DISTINCT FROM
               (to_jsonb(OLD) - ARRAY['wf_instance_id','updated_at']::text[]) THEN
                RAISE EXCEPTION '已提交报销单仅允许回填审批实例'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NOT v_maint THEN
                PERFORM auth.require_permission('expense.reimbursement.submit');
                IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.applicant_id THEN
                    RAISE EXCEPTION '仅申请人可绑定报销审批实例'
                        USING ERRCODE = '42501';
                END IF;
            END IF;
        ELSIF OLD.status = 'PAID' AND NEW.voucher_id IS DISTINCT FROM OLD.voucher_id THEN
            IF (to_jsonb(NEW) - ARRAY['voucher_id','updated_at']::text[])
               IS DISTINCT FROM
               (to_jsonb(OLD) - ARRAY['voucher_id','updated_at']::text[]) THEN
                RAISE EXCEPTION '已付款报销单仅允许回填凭证'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NOT v_maint THEN
                PERFORM auth.require_permission('expense.reimbursement.post');
                IF v_uid IS NULL THEN
                    RAISE EXCEPTION '缺少报销过账会话身份'
                        USING ERRCODE = '42501';
                END IF;
            END IF;
        ELSE
            RAISE EXCEPTION '报销单状态 % 已锁定，禁止修改', OLD.status
                USING ERRCODE = 'P0001';
        END IF;

        -- 审批实例仅允许由空绑定写入一次，且须同公司、同申请人、同单据并仍在运行
        IF NEW.wf_instance_id IS DISTINCT FROM OLD.wf_instance_id THEN
            IF OLD.wf_instance_id IS NOT NULL OR NEW.wf_instance_id IS NULL THEN
                RAISE EXCEPTION '报销单审批实例不允许替换或解绑'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NOT EXISTS (
                SELECT 1 FROM wf.instances i
                 WHERE i.id = NEW.wf_instance_id
                   AND i.company_id = OLD.company_id
                   AND i.business_type IN ('REIMBURSEMENT', 'expense_reimbursement')
                   AND i.business_id = OLD.id
                   AND i.initiator_id = OLD.applicant_id
                   AND i.status = 'RUNNING' AND i.deleted_at IS NULL) THEN
                RAISE EXCEPTION '审批实例与报销单的公司、申请人或业务单号不匹配'
                    USING ERRCODE = 'P0001';
            END IF;
        END IF;

        -- 凭证必须同公司、由本报销单生成且仍为草稿，禁止挂接其他单据凭证
        IF NEW.voucher_id IS DISTINCT FROM OLD.voucher_id THEN
            IF OLD.voucher_id IS NOT NULL OR NEW.voucher_id IS NULL THEN
                RAISE EXCEPTION '报销单凭证不允许替换或解绑'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NOT EXISTS (
                SELECT 1 FROM gl.vouchers v
                 WHERE v.id = NEW.voucher_id AND v.company_id = OLD.company_id
                   AND v.source_type = 'EXPENSE' AND v.source_id = OLD.id
                   AND v.status = 'DRAFT' AND v.deleted_at IS NULL) THEN
                RAISE EXCEPTION '报销凭证必须为本单据生成的草稿凭证'
                    USING ERRCODE = 'P0001';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    -- 驳回、退回与提交仅申请人可操作，提交前库内复核明细非空且头行金额一致
    IF OLD.status = 'REJECTED' AND NEW.status = 'DRAFT' THEN
        IF (to_jsonb(NEW) - ARRAY['status','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','updated_at']::text[]) THEN
            RAISE EXCEPTION '驳回退回草稿只允许变更状态'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('expense.reimbursement.update');
            IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.applicant_id THEN
                RAISE EXCEPTION '仅申请人可退回修改报销单'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    IF OLD.status = 'DRAFT' AND NEW.status = 'SUBMITTED' THEN
        IF (to_jsonb(NEW) - ARRAY['status','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','updated_at']::text[]) THEN
            RAISE EXCEPTION '报销提交只允许变更状态'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('expense.reimbursement.submit');
            IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.applicant_id THEN
                RAISE EXCEPTION '仅申请人可提交报销单'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        SELECT count(*), COALESCE(sum(amount), 0) INTO v_cnt, v_sum
          FROM expense.reimbursement_lines
         WHERE reimbursement_id = OLD.id AND deleted_at IS NULL;
        IF v_cnt = 0 OR v_sum <> OLD.amount THEN
            RAISE EXCEPTION '报销单提交前必须存在有效明细且合计等于报销总额'
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;

    -- 审批与驳回须有审批权限点并隔离申请人，审批人取会话身份并同步审批实例终态
    IF OLD.status = 'SUBMITTED' AND NEW.status IN ('APPROVED', 'REJECTED') THEN
        IF (to_jsonb(NEW) - ARRAY['status','reviewed_by','reviewed_at','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','reviewed_by','reviewed_at','updated_at']::text[]) THEN
            RAISE EXCEPTION '报销审批只允许变更状态与审批留痕'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('expense.reimbursement.approve');
            IF v_uid IS NULL OR v_uid = OLD.applicant_id THEN
                RAISE EXCEPTION '报销审批职责分离失败：申请人不得审批本人报销单'
                    USING ERRCODE = '42501';
            END IF;
            NEW.reviewed_by := v_uid;
            NEW.reviewed_at := now();
        END IF;
        IF NEW.wf_instance_id IS NOT NULL THEN
            UPDATE wf.instances
               SET status = NEW.status, updated_at = now()
             WHERE id = NEW.wf_instance_id AND company_id = NEW.company_id
               AND business_id = NEW.id AND status = 'RUNNING' AND deleted_at IS NULL;
        END IF;
        RETURN NEW;
    END IF;

    -- 付款须有付款权限且付款人不是申请人，留痕取会话身份
    IF OLD.status = 'APPROVED' AND NEW.status = 'PAID' THEN
        IF (to_jsonb(NEW) - ARRAY['status','paid_by','paid_at','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','paid_by','paid_at','updated_at']::text[]) THEN
            RAISE EXCEPTION '报销付款只允许变更状态与付款留痕'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('expense.reimbursement.pay');
            IF v_uid IS NULL OR v_uid = OLD.applicant_id THEN
                RAISE EXCEPTION '报销付款职责分离失败：申请人不得付款给本人'
                    USING ERRCODE = '42501';
            END IF;
            NEW.paid_by := v_uid;
            NEW.paid_at := now();
        END IF;
        RETURN NEW;
    END IF;

    -- 过账须有过账权限且凭证已绑定、同源、同公司并仍为草稿
    IF OLD.status = 'PAID' AND NEW.status = 'POSTED' THEN
        IF (to_jsonb(NEW) - ARRAY['status','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','updated_at']::text[]) THEN
            RAISE EXCEPTION '报销过账只允许变更状态'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('expense.reimbursement.post');
            IF v_uid IS NULL THEN
                RAISE EXCEPTION '缺少报销过账会话身份'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        IF NEW.voucher_id IS NULL OR NOT EXISTS (
            SELECT 1 FROM gl.vouchers v
             WHERE v.id = NEW.voucher_id AND v.company_id = NEW.company_id
               AND v.source_type = 'EXPENSE' AND v.source_id = NEW.id
               AND v.status = 'DRAFT' AND v.deleted_at IS NULL) THEN
            RAISE EXCEPTION '报销单过账前须先生成本单据的草稿凭证'
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;

    RAISE EXCEPTION '非法的报销状态流转：% -> %', OLD.status, NEW.status
        USING ERRCODE = 'P0001';
END
$$;

DROP TRIGGER IF EXISTS trg_reimburse_status_check ON expense.reimbursements;
CREATE TRIGGER trg_reimburse_status_check
    BEFORE INSERT OR UPDATE ON expense.reimbursements
    FOR EACH ROW EXECUTE FUNCTION expense.fn_reimburse_status_check();

-- 报销明细仅父单草稿且为申请人本人可写，提交后拒绝任何增改删与软删
CREATE OR REPLACE FUNCTION expense.fn_reimburse_line_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = expense, pg_catalog
AS $$
DECLARE
    v_id      uuid;
    v_status  text;
    v_app     uuid;
    v_uid     uuid := auth.current_uid();
    v_maint   boolean := session_user IN ('fms_admin', 'postgres');
BEGIN
    IF v_maint THEN
        RETURN COALESCE(NEW, OLD);
    END IF;
    IF TG_OP = 'DELETE' THEN
        v_id := OLD.reimbursement_id;
    ELSE
        v_id := NEW.reimbursement_id;
    END IF;
    SELECT r.status, r.applicant_id INTO v_status, v_app
      FROM expense.reimbursements r
     WHERE r.id = v_id AND r.deleted_at IS NULL;
    IF v_status IS DISTINCT FROM 'DRAFT' OR v_app IS DISTINCT FROM v_uid THEN
        RAISE EXCEPTION '仅申请人可修改草稿报销单明细'
            USING ERRCODE = '42501';
    END IF;
    IF NOT (auth.has_permission('expense.reimbursement.update')
            OR auth.has_permission('expense.reimbursement.create')) THEN
        RAISE EXCEPTION '缺少报销明细维护权限'
            USING ERRCODE = '42501';
    END IF;
    IF TG_OP = 'UPDATE' AND (NEW.reimbursement_id IS DISTINCT FROM OLD.reimbursement_id
                            OR NEW.company_id IS DISTINCT FROM OLD.company_id) THEN
        RAISE EXCEPTION '报销明细不允许改挂其他单据或公司'
            USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE(NEW, OLD);
END
$$;

DROP TRIGGER IF EXISTS trg_reimburse_line_guard ON expense.reimbursement_lines;
CREATE TRIGGER trg_reimburse_line_guard
    BEFORE INSERT OR UPDATE OR DELETE ON expense.reimbursement_lines
    FOR EACH ROW EXECUTE FUNCTION expense.fn_reimburse_line_guard();

-- 预算计划仅草稿可编辑，创建人提交，非创建人凭审批权限批准并强制写入审批人
CREATE OR REPLACE FUNCTION budget.fn_plan_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = budget, pg_catalog
AS $$
DECLARE
    v_uid   uuid := auth.current_uid();
    v_maint boolean := session_user IN ('fms_admin', 'postgres');
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF v_maint THEN
            RETURN NEW;
        END IF;
        IF NEW.status <> 'DRAFT' OR NEW.version <> 0
           OR NEW.approved_by IS NOT NULL OR NEW.approved_at IS NOT NULL THEN
            RAISE EXCEPTION '预算计划仅允许以草稿初始版本创建'
                USING ERRCODE = 'P0001';
        END IF;
        PERFORM auth.require_permission('budget.plan.create');
        IF v_uid IS NULL OR v_uid IS DISTINCT FROM NEW.created_by THEN
            RAISE EXCEPTION '预算计划创建人必须为当前会话用户'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.status = OLD.status THEN
        IF OLD.status <> 'DRAFT' THEN
            RAISE EXCEPTION '预算计划状态 % 已锁定，禁止修改', OLD.status
                USING ERRCODE = 'P0001';
        END IF;
        IF (to_jsonb(NEW) - ARRAY['period','account_id','dept_id','amount','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['period','account_id','dept_id','amount','updated_at']::text[]) THEN
            RAISE EXCEPTION '草稿预算计划仅允许修改期间、科目、部门与金额'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('budget.plan.update');
            IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.created_by THEN
                RAISE EXCEPTION '仅创建人可修改预算计划'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    IF OLD.status = 'DRAFT' AND NEW.status = 'SUBMITTED' THEN
        IF (to_jsonb(NEW) - ARRAY['status','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','updated_at']::text[]) THEN
            RAISE EXCEPTION '预算计划提交只允许变更状态'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('budget.plan.update');
            IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.created_by THEN
                RAISE EXCEPTION '仅创建人可提交预算计划'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    IF OLD.status = 'SUBMITTED' AND NEW.status = 'APPROVED' THEN
        IF (to_jsonb(NEW) - ARRAY['status','approved_by','approved_at','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','approved_by','approved_at','updated_at']::text[]) THEN
            RAISE EXCEPTION '预算计划审批只允许变更状态与审批留痕'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('budget.plan.approve');
            IF v_uid IS NULL OR v_uid = OLD.created_by THEN
                RAISE EXCEPTION '创建人不能审批本人预算计划'
                    USING ERRCODE = '42501';
            END IF;
            NEW.approved_by := v_uid;
            NEW.approved_at := now();
        END IF;
        RETURN NEW;
    END IF;

    RAISE EXCEPTION '非法的预算计划状态流转：% -> %', OLD.status, NEW.status
        USING ERRCODE = 'P0001';
END
$$;

DROP TRIGGER IF EXISTS trg_budget_plan_guard ON budget.budget_plans;
CREATE TRIGGER trg_budget_plan_guard
    BEFORE INSERT OR UPDATE ON budget.budget_plans
    FOR EACH ROW EXECUTE FUNCTION budget.fn_plan_guard();

-- 预算调整草稿记录创建人，批准与驳回仅非创建人持审批权限可操作并强制留痕
CREATE OR REPLACE FUNCTION budget.fn_adjustment_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = budget, pg_catalog
AS $$
DECLARE
    v_uid   uuid := auth.current_uid();
    v_maint boolean := session_user IN ('fms_admin', 'postgres');
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF v_maint THEN
            RETURN NEW;
        END IF;
        IF NEW.status <> 'DRAFT' OR NEW.adjusted_by IS NOT NULL
           OR NEW.adjusted_at IS NOT NULL THEN
            RAISE EXCEPTION '预算调整单仅允许以草稿创建'
                USING ERRCODE = 'P0001';
        END IF;
        PERFORM auth.require_permission('budget.adjustment.create');
        IF v_uid IS NULL OR v_uid IS DISTINCT FROM NEW.created_by THEN
            RAISE EXCEPTION '预算调整单创建人必须为当前会话用户'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;

    IF OLD.status = 'DRAFT' AND NEW.status IN ('APPROVED', 'REJECTED') THEN
        IF (to_jsonb(NEW) - ARRAY['status','adjusted_by','adjusted_at','updated_at']::text[])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status','adjusted_by','adjusted_at','updated_at']::text[]) THEN
            RAISE EXCEPTION '预算调整审批只允许变更状态与审批留痕'
                USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_maint THEN
            PERFORM auth.require_permission('budget.adjustment.approve');
            IF v_uid IS NULL OR v_uid = OLD.created_by THEN
                RAISE EXCEPTION '创建人不能审批本人预算调整单'
                    USING ERRCODE = '42501';
            END IF;
            NEW.adjusted_by := v_uid;
            NEW.adjusted_at := now();
        END IF;
        RETURN NEW;
    END IF;

    RAISE EXCEPTION '预算调整单状态 % 不允许修改或非法流转到 %', OLD.status, NEW.status
        USING ERRCODE = 'P0001';
END
$$;

DROP TRIGGER IF EXISTS trg_budget_adjustment_guard ON budget.budget_adjustments;
CREATE TRIGGER trg_budget_adjustment_guard
    BEFORE INSERT OR UPDATE ON budget.budget_adjustments
    FOR EACH ROW EXECUTE FUNCTION budget.fn_adjustment_guard();

-- 受控软删除统一出口，属主保持postgres且禁止SET ROLE
-- 审批与核算单据仅在允许的草稿状态可删，流程实例与任务须经引擎软删
RESET ROLE;
CREATE OR REPLACE FUNCTION auth.fn_soft_delete(p_schema text, p_table text, p_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = auth, pg_catalog, public
AS $$
DECLARE
    v_company_id uuid;
    v_rc         bigint;
    v_whitelist  text[] := ARRAY[
        'gl.vouchers','gl.voucher_lines','gl.chart_accounts','gl.fx_rates',
        'ar.customers','ar.invoices','ar.receipts','ar.receipt_allocations','ar.bad_debt_provision',
        'ap.suppliers','ap.invoices','ap.payments','ap.payment_allocations',
        'ap.reconciliations','ap.reconciliation_lines',
        'cash.bank_accounts','cash.transactions','cash.bank_statements',
        'cash.bank_statement_lines','cash.reconcile_runs',
        'um.users','um.api_keys','um.roles','um.role_perm',
        'org.companies','org.departments','org.positions','org.employees',
        'fa.assets','fa.depreciation_runs',
        'expense.reimbursements','expense.reimbursement_lines',
        'budget.budget_plans','budget.budget_adjustments',
        'wf.definitions','wf.instances','wf.tasks'];
BEGIN
    IF (p_schema || '.' || p_table) <> ALL (v_whitelist) THEN
        RAISE EXCEPTION 'fn_soft_delete: 表 %s.%s 不在软删除白名单', p_schema, p_table;
    END IF;
    IF auth.current_uid() IS NULL AND current_user <> 'fms_admin' THEN
        RETURN false;
    END IF;

    IF p_schema = 'gl' AND p_table = 'vouchers' THEN
        IF NOT EXISTS (SELECT 1 FROM gl.vouchers WHERE id = p_id
                        AND deleted_at IS NULL AND status = 'DRAFT') THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿凭证可删除';
        END IF;
    ELSIF p_schema = 'gl' AND p_table = 'voucher_lines' THEN
        IF NOT EXISTS (SELECT 1 FROM gl.voucher_lines vl
                         JOIN gl.vouchers v ON v.id = vl.voucher_id
                        WHERE vl.id = p_id AND vl.deleted_at IS NULL
                          AND v.deleted_at IS NULL AND v.status = 'DRAFT') THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿凭证分录可删除';
        END IF;
    ELSIF p_schema = 'expense' AND p_table = 'reimbursements' THEN
        IF NOT EXISTS (SELECT 1 FROM expense.reimbursements WHERE id = p_id
                        AND deleted_at IS NULL AND status = 'DRAFT') THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿报销单可删除';
        END IF;
    ELSIF p_schema = 'expense' AND p_table = 'reimbursement_lines' THEN
        IF NOT EXISTS (SELECT 1 FROM expense.reimbursement_lines l
                         JOIN expense.reimbursements r ON r.id = l.reimbursement_id
                        WHERE l.id = p_id AND l.deleted_at IS NULL
                          AND r.deleted_at IS NULL AND r.status = 'DRAFT') THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿报销单明细可删除';
        END IF;
    ELSIF p_schema = 'budget' AND p_table = 'budget_plans' THEN
        IF NOT EXISTS (SELECT 1 FROM budget.budget_plans WHERE id = p_id
                        AND deleted_at IS NULL AND status = 'DRAFT') THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿预算计划可删除';
        END IF;
    ELSIF p_schema = 'budget' AND p_table = 'budget_adjustments' THEN
        IF NOT EXISTS (SELECT 1 FROM budget.budget_adjustments WHERE id = p_id
                        AND deleted_at IS NULL AND status = 'DRAFT') THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿预算调整单可删除';
        END IF;
    ELSIF p_schema = 'wf' AND p_table = 'definitions' THEN
        IF NOT EXISTS (SELECT 1 FROM wf.definitions WHERE id = p_id
                        AND deleted_at IS NULL AND status IN ('DRAFT', 'DISABLED')) THEN
            RAISE EXCEPTION 'fn_soft_delete: 仅草稿或已停用的流程定义可删除';
        END IF;
    ELSIF p_schema = 'wf' AND p_table IN ('instances', 'tasks') THEN
        RAISE EXCEPTION 'fn_soft_delete: 流程实例与任务只能由审批引擎维护';
    END IF;

    EXECUTE format('SELECT company_id FROM %I.%I WHERE id = $1 AND deleted_at IS NULL',
                   p_schema, p_table)
        INTO v_company_id USING p_id;
    IF v_company_id IS NULL THEN
        RETURN false;
    END IF;
    IF NOT auth.can_access_org(v_company_id) AND NOT auth.is_admin() THEN
        RAISE EXCEPTION 'fn_soft_delete: 无公司 % 数据范围权限', v_company_id;
    END IF;
    EXECUTE format('UPDATE %I.%I SET deleted_at = now() WHERE id = $1 AND deleted_at IS NULL',
                   p_schema, p_table)
        USING p_id;
    GET DIAGNOSTICS v_rc = ROW_COUNT;
    RETURN v_rc > 0;
END $$;
REVOKE EXECUTE ON FUNCTION auth.fn_soft_delete(text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION auth.fn_soft_delete(text, text, uuid) TO fms_operator;
COMMENT ON FUNCTION auth.fn_soft_delete(text, text, uuid)
    IS '软删除统一出口（SECURITY DEFINER，属主 postgres）：白名单、公司范围与业务状态三重收敛后置 deleted_at=now()';
