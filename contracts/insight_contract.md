# insight_contract.md

## Insight 输出结构

每条 insight 必须包含：

```json
{
  "title": "短标题",
  "observation": "观察到了什么",
  "evidence": [{"metric": "steps", "period": "2026-06-15..2026-06-21", "value": "..."}],
  "explanation": "基于个人 baseline 的非诊断解释",
  "suggestion": "低风险、可执行建议",
  "confidence": "low|medium|high",
  "feedback_hint": "用户可标记有用/无用/不准确"
}
```

## 禁止输出

```text
疾病诊断
用药建议
治疗方案
紧急医疗判断
恐吓式结论
对心理状态或疾病的自动推断
自动通知第三方
```

## 低置信度必须说明

```text
数据不足
部分授权
睡眠 / workout 延迟补全
基线窗口太短
近期有缺失天数
```

## Today Brief 个人 baseline

```text
只使用本地日汇总，不包含 raw samples
只覆盖 steps、sleep_duration_h、workout_count
baseline window 排除 latest day
当前值与 baseline evidence 分别标注日期范围
当前展示指标的 baseline 少于 2 个聚合日值时，不做对比并输出固定非诊断低置信度说明
```

## 高风险表达模板

当用户输入高风险症状或要求诊断时，OpenClaw 应拒绝诊断并建议寻求专业医疗帮助。MVP 不实现紧急告警系统。
