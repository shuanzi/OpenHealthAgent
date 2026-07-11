function formatNumber(value) {
  return Number.isInteger(value) ? String(value) : String(Number(value.toFixed(2)));
}

export function buildTodayBrief(context) {
  const period = context?.period || {};
  const daily = Array.isArray(context?.daily_metrics) ? context.daily_metrics : [];
  const latest = daily.at(-1) || null;
  const endDate = period.end_date || latest?.date || "数据不足";
  const evidenceDate = latest?.date || endDate;
  const evidencePeriod = `${evidenceDate}..${evidenceDate}`;
  const evidence = [];
  if (Number.isFinite(latest?.steps)) {
    evidence.push({ metric: "steps", period: evidencePeriod, value: formatNumber(latest.steps) });
  }
  if (Number.isFinite(latest?.sleep_duration_h)) {
    evidence.push({ metric: "sleep_duration_h", period: evidencePeriod, value: `${formatNumber(latest.sleep_duration_h)} h` });
  }
  if (Number.isFinite(latest?.workout_count)) {
    evidence.push({ metric: "workout_count", period: evidencePeriod, value: formatNumber(latest.workout_count) });
  }

  const quality = context?.data_quality || {};
  const lowConfidence =
    !latest ||
    quality.partial_authorization === true ||
    Number(quality.missing_days || 0) > 0 ||
    (Array.isArray(quality.low_confidence_reasons) && quality.low_confidence_reasons.length > 0);
  let observation = "当前聚合 context 暂无可用日数据。";
  if (latest) {
    const steps = Number.isFinite(latest.steps) ? formatNumber(latest.steps) : "未记录";
    const sleep = Number.isFinite(latest.sleep_duration_h) ? formatNumber(latest.sleep_duration_h) : "未记录";
    const workouts = Number.isFinite(latest.workout_count) ? formatNumber(latest.workout_count) : "未记录";
    observation = `最近记录显示 ${steps} 步、睡眠 ${sleep} 小时，并有 ${workouts} 次运动。`;
  }
  return {
    title: `Today Brief · ${endDate}`,
    observation,
    evidence,
    explanation: lowConfidence
      ? "当前只有部分授权或日期缺失，因此这是一份基于可用聚合数据的非诊断性说明。"
      : "这是一份基于当前可用聚合趋势与个人数据范围的非诊断性说明。",
    suggestion: latest
      ? "今天可以按舒适节奏保持日常活动，并继续观察睡眠与恢复趋势。"
      : "可先确认同步和授权状态，待有更多数据后再观察趋势。",
    confidence: lowConfidence ? "low" : "medium",
    feedback_hint: "可将这份简报标记为有用、无用或不准确。",
  };
}
