function formatNumber(value) {
  return Number.isInteger(value) ? String(value) : String(Number(value.toFixed(2)));
}

const MIN_PERSONAL_BASELINE_COUNT = 2;
const TODAY_BRIEF_METRICS = [
  ["steps", ""],
  ["sleep_duration_h", " h"],
  ["workout_count", ""],
];

function buildLowConfidenceReasons(quality, baselineSufficient) {
  const reasons = [];
  if (!baselineSufficient) reasons.push("个人 baseline 数据不足");
  if (quality?.partial_authorization === true) reasons.push("部分健康数据授权未完成");
  const missingDays = Number(quality?.missing_days || 0);
  if (missingDays > 0) reasons.push(`覆盖期缺失 ${formatNumber(missingDays)} 天`);
  if (Array.isArray(quality?.low_confidence_reasons)) {
    for (const reason of quality.low_confidence_reasons) {
      if (typeof reason === "string" && reason.trim()) reasons.push(reason.trim());
    }
  }
  return [...new Set(reasons)];
}

function buildExplanation(baselineSufficient, qualityLowConfidence, quality) {
  const base = baselineSufficient
    ? "这是当前值与个人聚合 baseline 的非诊断性对比；baseline 不包含最新记录日。"
    : "个人 baseline 数据不足，因此暂不进行当前值对比；这是一份基于可用聚合数据的非诊断性低置信度说明。";
  const reasons = buildLowConfidenceReasons(quality, baselineSufficient);
  if (!qualityLowConfidence && reasons.length === 0) return base;
  return `${base} 低置信度原因：${reasons.join("；")}。`;
}

function usablePersonalBaseline(baseline, latestDate) {
  return Boolean(
    baseline &&
    typeof baseline === "object" &&
    baseline.window &&
    typeof baseline.window.start_date === "string" &&
    typeof baseline.window.end_date === "string" &&
    typeof latestDate === "string" &&
    baseline.window.end_date < latestDate &&
    Number.isInteger(baseline.count) &&
    baseline.count >= MIN_PERSONAL_BASELINE_COUNT &&
    Number.isFinite(baseline.mean)
  );
}

export function buildTodayBrief(context) {
  const period = context?.period || {};
  const daily = Array.isArray(context?.daily_metrics) ? context.daily_metrics : [];
  const latest = daily.at(-1) || null;
  const endDate = period.end_date || latest?.date || "数据不足";
  const evidenceDate = latest?.date || endDate;
  const evidencePeriod = `${evidenceDate}..${evidenceDate}`;
  const baselines = new Map(
    (Array.isArray(context?.personal_baselines) ? context.personal_baselines : [])
      .filter((item) => item && typeof item === "object")
      .map((item) => [item.metric, item]),
  );
  const availableMetrics = TODAY_BRIEF_METRICS
    .map(([metric]) => metric)
    .filter((metric) => Number.isFinite(latest?.[metric]));
  const baselineSufficient =
    availableMetrics.length > 0 &&
    availableMetrics.every((metric) => usablePersonalBaseline(baselines.get(metric), evidenceDate));
  const evidence = [];
  for (const [metric, suffix] of TODAY_BRIEF_METRICS) {
    if (!Number.isFinite(latest?.[metric])) continue;
    evidence.push({ metric, period: evidencePeriod, value: `${formatNumber(latest[metric])}${suffix}` });
    if (baselineSufficient) {
      const baseline = baselines.get(metric);
      evidence.push({
        metric,
        period: `${baseline.window.start_date}..${baseline.window.end_date}`,
        value: `个人 baseline 均值 ${formatNumber(baseline.mean)}${suffix}（${baseline.count} 天）`,
      });
    }
  }

  const quality = context?.data_quality || {};
  const qualityLowConfidence =
    !latest ||
    quality.partial_authorization === true ||
    Number(quality.missing_days || 0) > 0 ||
    (Array.isArray(quality.low_confidence_reasons) && quality.low_confidence_reasons.length > 0);
  const lowConfidence = qualityLowConfidence || !baselineSufficient;
  let observation = "当前聚合 context 暂无可用日数据。";
  if (latest) {
    let steps = Number.isFinite(latest.steps) ? formatNumber(latest.steps) : "未记录";
    let sleep = Number.isFinite(latest.sleep_duration_h) ? formatNumber(latest.sleep_duration_h) : "未记录";
    let workouts = Number.isFinite(latest.workout_count) ? formatNumber(latest.workout_count) : "未记录";
    if (baselineSufficient) {
      steps += " 步";
      sleep += " 小时";
      workouts += " 次运动";
      if (availableMetrics.includes("steps")) {
        steps += `（个人 baseline 均值 ${formatNumber(baselines.get("steps").mean)}）`;
      }
      if (availableMetrics.includes("sleep_duration_h")) {
        sleep += `（个人 baseline 均值 ${formatNumber(baselines.get("sleep_duration_h").mean)}）`;
      }
      if (availableMetrics.includes("workout_count")) {
        workouts += `（个人 baseline 均值 ${formatNumber(baselines.get("workout_count").mean)}）`;
      }
      observation = `最近记录显示 ${steps}、睡眠 ${sleep}，并有 ${workouts}。`;
    } else {
      observation = `最近记录显示 ${steps} 步、睡眠 ${sleep} 小时，并有 ${workouts} 次运动。`;
    }
  }
  return {
    title: `Today Brief · ${endDate}`,
    observation,
    evidence,
    explanation: buildExplanation(baselineSufficient, qualityLowConfidence, quality),
    suggestion: latest
      ? "今天可以按舒适节奏保持日常活动，并继续观察睡眠与恢复趋势。"
      : "可先确认同步和授权状态，待有更多数据后再观察趋势。",
    confidence: lowConfidence ? "low" : "medium",
    feedback_hint: "可将这份简报标记为有用、无用或不准确。",
  };
}
