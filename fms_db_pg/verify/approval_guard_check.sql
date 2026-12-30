-- 审批与职责分离闸门的安装核对
-- 只读检查对象、列、触发器、权限点与生效授权，执行库fms

CREATE TEMP TABLE IF NOT EXISTS approval_guard_check_results (check_name text PRIMARY KEY, ok boolean);

DO $$
DECLARE
    v_ok boolean := true;
    v_miss text := '';
BEGIN
    IF to_regprocedure('expense.fn_reimburse_status_check()') IS NULL THEN v_miss := v_miss || 'expense.fn_reimburse_status_check '; v_ok := false; END IF;
    IF to_regprocedure('expense.fn_reimburse_line_guard()') IS NULL THEN v_miss := v_miss || 'expense.fn_reimburse_line_guard '; v_ok := false; END IF;
    IF to_regprocedure('budget.fn_plan_guard()') IS NULL THEN v_miss := v_miss || 'budget.fn_plan_guard '; v_ok := false; END IF;
    IF to_regprocedure('budget.fn_adjustment_guard()') IS NULL THEN v_miss := v_miss || 'budget.fn_adjustment_guard '; v_ok := false; END IF;
    IF v_ok THEN
        RAISE NOTICE 'PASS: approval_guard-函数对象齐全';
    ELSE
        RAISE NOTICE 'FAIL: approval_guard-函数对象缺失（%）', v_miss;
    END IF;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-函数对象齐全', v_ok);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FAIL: approval_guard-函数对象齐全（异常：%）', SQLERRM;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-函数对象齐全', false);
END $$;

DO $$
DECLARE
    v_ok boolean := true;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'expense' AND table_name = 'reimbursements'
                      AND column_name = 'reviewed_by') THEN v_ok := false; END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'expense' AND table_name = 'reimbursements'
                      AND column_name = 'reviewed_at') THEN v_ok := false; END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'expense' AND table_name = 'reimbursements'
                      AND column_name = 'paid_by') THEN v_ok := false; END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'expense' AND table_name = 'reimbursements'
                      AND column_name = 'paid_at') THEN v_ok := false; END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'budget' AND table_name = 'budget_adjustments'
                      AND column_name = 'created_by') THEN v_ok := false; END IF;
    IF EXISTS (SELECT 1 FROM budget.budget_adjustments WHERE created_by IS NULL) THEN v_ok := false; END IF;
    IF v_ok THEN
        RAISE NOTICE 'PASS: approval_guard-审批留痕列与调整单创建人已落库';
    ELSE
        RAISE NOTICE 'FAIL: approval_guard-审批留痕列缺失或调整单创建人未回填';
    END IF;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-审批留痕列与调整单创建人已落库', v_ok);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FAIL: approval_guard-审批留痕列（异常：%）', SQLERRM;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-审批留痕列与调整单创建人已落库', false);
END $$;

DO $$
DECLARE
    v_ok boolean := true;
    v_cnt int;
BEGIN
    SELECT count(*) INTO v_cnt FROM pg_trigger
     WHERE tgrelid = 'expense.reimbursements'::regclass
       AND tgname = 'trg_reimburse_status_check' AND tgenabled = 'O';
    IF v_cnt <> 1 THEN v_ok := false; END IF;
    SELECT count(*) INTO v_cnt FROM pg_trigger
     WHERE tgrelid = 'expense.reimbursement_lines'::regclass
       AND tgname = 'trg_reimburse_line_guard' AND tgenabled = 'O';
    IF v_cnt <> 1 THEN v_ok := false; END IF;
    SELECT count(*) INTO v_cnt FROM pg_trigger
     WHERE tgrelid = 'budget.budget_plans'::regclass
       AND tgname = 'trg_budget_plan_guard' AND tgenabled = 'O';
    IF v_cnt <> 1 THEN v_ok := false; END IF;
    SELECT count(*) INTO v_cnt FROM pg_trigger
     WHERE tgrelid = 'budget.budget_adjustments'::regclass
       AND tgname = 'trg_budget_adjustment_guard' AND tgenabled = 'O';
    IF v_cnt <> 1 THEN v_ok := false; END IF;
    IF v_ok THEN
        RAISE NOTICE 'PASS: approval_guard-四组审批触发器已启用';
    ELSE
        RAISE NOTICE 'FAIL: approval_guard-审批触发器缺失或未启用';
    END IF;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-四组审批触发器已启用', v_ok);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FAIL: approval_guard-审批触发器（异常：%）', SQLERRM;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-四组审批触发器已启用', false);
END $$;

DO $$
DECLARE
    v_ok boolean := true;
BEGIN
    IF has_table_privilege('fms_operator', 'wf.instances', 'INSERT')
       OR has_table_privilege('fms_operator', 'wf.instances', 'UPDATE')
       OR has_table_privilege('fms_operator', 'wf.tasks', 'INSERT')
       OR has_table_privilege('fms_operator', 'wf.tasks', 'UPDATE')
       OR has_table_privilege('fms_operator', 'wf.task_events', 'INSERT') THEN
        v_ok := false;
    END IF;
    IF has_function_privilege('fms_operator', 'wf.fn_claim_task(uuid,uuid)', 'EXECUTE')
       OR has_function_privilege('fms_operator', 'wf.fn_complete_task(uuid,uuid,text,text)', 'EXECUTE') THEN
        v_ok := false;
    END IF;
    IF NOT has_function_privilege('fms_operator', 'wf.claim_task(uuid)', 'EXECUTE')
       OR NOT has_function_privilege('fms_operator', 'wf.complete_task(uuid,text,text)', 'EXECUTE') THEN
        v_ok := false;
    END IF;
    IF has_table_privilege('fms_operator', 'wf.instances', 'SELECT') = false
       OR has_table_privilege('fms_operator', 'wf.tasks', 'SELECT') = false THEN
        v_ok := false;
    END IF;
    IF v_ok THEN
        RAISE NOTICE 'PASS: approval_guard-流程表只读且仅会话包装入口可执行';
    ELSE
        RAISE NOTICE 'FAIL: approval_guard-流程表或函数授权未收敛';
    END IF;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-流程表只读且仅会话包装入口可执行', v_ok);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FAIL: approval_guard-流程授权核对（异常：%）', SQLERRM;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-流程表只读且仅会话包装入口可执行', false);
END $$;

DO $$
DECLARE
    v_ok boolean := true;
    v_cnt int;
BEGIN
    SELECT count(*) INTO v_cnt
      FROM um.role_perm rp
      JOIN um.roles r ON r.id = rp.role_id AND r.deleted_at IS NULL
      JOIN um.permissions p ON p.id = rp.perm_id AND p.deleted_at IS NULL
     WHERE r.code = 'approver'
       AND p.identifier IN ('expense.reimbursement.approve', 'budget.plan.approve',
                            'budget.adjustment.approve', 'wf.instance.approve', 'wf.instance.reject');
    IF v_cnt <> 5 THEN v_ok := false; END IF;
    SELECT count(*) INTO v_cnt
      FROM um.role_perm rp
      JOIN um.roles r ON r.id = rp.role_id AND r.deleted_at IS NULL
      JOIN um.permissions p ON p.id = rp.perm_id AND p.deleted_at IS NULL
     WHERE r.code = 'cashier'
       AND p.identifier IN ('expense.reimbursement.pay', 'expense.reimbursement.post', 'expense.reimbursement.reverse');
    IF v_cnt <> 3 THEN v_ok := false; END IF;
    SELECT count(*) INTO v_cnt
      FROM um.role_perm rp
      JOIN um.roles r ON r.id = rp.role_id AND r.deleted_at IS NULL
      JOIN um.permissions p ON p.id = rp.perm_id AND p.deleted_at IS NULL
     WHERE r.code = 'accountant'
       AND p.identifier IN ('expense.reimbursement.create', 'expense.reimbursement.submit', 'budget.plan.create');
    IF v_cnt <> 3 THEN v_ok := false; END IF;
    SELECT count(*) INTO v_cnt
      FROM um.role_perm rp
      JOIN um.roles r ON r.id = rp.role_id AND r.deleted_at IS NULL
      JOIN um.permissions p ON p.id = rp.perm_id AND p.deleted_at IS NULL
     WHERE r.code IN ('accountant', 'cashier')
       AND p.identifier IN ('wf.instance.approve', 'wf.instance.reject');
    IF v_cnt <> 0 THEN v_ok := false; END IF;
    IF v_ok THEN
        RAISE NOTICE 'PASS: approval_guard-职责角色审批与制单权限已分离';
    ELSE
        RAISE NOTICE 'FAIL: approval_guard-职责角色权限矩阵不完整或仍含旧自审授权';
    END IF;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-职责角色审批与制单权限已分离', v_ok);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FAIL: approval_guard-权限矩阵（异常：%）', SQLERRM;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-职责角色审批与制单权限已分离', false);
END $$;

DO $$
DECLARE
    v_ok boolean := true;
    v_src text;
BEGIN
    SELECT prosrc INTO v_src FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'expense' AND p.proname = 'fn_reimburse_status_check' LIMIT 1;
    IF v_src IS NULL OR position('expense.reimbursement.approve' in v_src) = 0
       OR position('reviewed_by' in v_src) = 0 OR position('reviewed_at' in v_src) = 0 THEN
        v_ok := false;
    END IF;
    SELECT prosrc INTO v_src FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'wf' AND p.proname = 'fn_activate_node' LIMIT 1;
    IF v_src IS NULL OR position('v_allow_self' in v_src) = 0
       OR position('发起人不得隐式自审' in v_src) = 0 THEN
        v_ok := false;
    END IF;
    SELECT prosrc INTO v_src FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'auth' AND p.proname = 'fn_soft_delete' LIMIT 1;
    IF v_src IS NULL OR position('仅草稿报销单可删除' in v_src) = 0
       OR position('流程实例与任务只能由审批引擎维护' in v_src) = 0 THEN
        v_ok := false;
    END IF;
    IF v_ok THEN
        RAISE NOTICE 'PASS: approval_guard-最终生效函数体包含审批身份与软删状态闸门';
    ELSE
        RAISE NOTICE 'FAIL: approval_guard-最终生效函数体被旧定义覆盖或缺少闸门';
    END IF;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-最终生效函数体包含审批身份与软删状态闸门', v_ok);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FAIL: approval_guard-函数体核对（异常：%）', SQLERRM;
    INSERT INTO approval_guard_check_results VALUES ('approval_guard-最终生效函数体包含审批身份与软删状态闸门', false);
END $$;

DO $$
DECLARE v_total int; v_fail int;
BEGIN
    SELECT count(*), count(*) FILTER (WHERE NOT ok)
      INTO v_total, v_fail
      FROM approval_guard_check_results;
    RAISE NOTICE 'approval_guard_check 汇总：% 项，通过 % 项，失败 % 项',
        v_total, v_total - v_fail, v_fail;
    IF v_fail > 0 THEN
        RAISE EXCEPTION 'approval_guard_check 存在 % 项失败', v_fail;
    END IF;
END $$;
