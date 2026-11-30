import Foundation

public enum WorkoutTypeLabel {
    public static func text(for type: String) -> String {
        if let label = namedTypes[type] { return label }
        if type.hasPrefix("healthkit_activity_") {
            let suffix = type.dropFirst("healthkit_activity_".count)
            if !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }) {
                if let activity = Int(suffix), let label = healthKitTypes[activity] { return label }
                return "运动记录 #\(suffix)"
            }
        }
        // Encode unknown text keys losslessly so future types stay distinct without exposing enum strings.
        let identifier = type.utf8.map { String(format: "%02X", Int($0)) }.joined()
        return identifier.isEmpty ? "运动记录（类型未标注）" : "运动记录 · 编号 \(identifier)"
    }

    private static let namedTypes: [String: String] = [
        "running": "跑步", "walking": "步行", "cycling": "骑行", "swimming": "游泳",
        "hiking": "徒步", "yoga": "瑜伽", "traditional_strength_training": "传统力量训练",
        "functional_strength_training": "功能性力量训练", "high_intensity_interval_training": "高强度间歇训练",
        "elliptical": "椭圆机", "rowing": "划船", "stair_climbing": "楼梯机", "stairs": "爬楼",
        "strength": "力量训练", "outdoor_running": "户外跑步", "indoor_running": "室内跑步",
        "indoor_cycling": "室内骑行", "outdoor_cycling": "户外骑行", "core_training": "核心训练",
        "pilates": "普拉提", "cooldown": "放松拉伸", "flexibility": "柔韧训练", "mixed_cardio": "混合有氧",
        "mind_and_body": "身心训练", "jump_rope": "跳绳", "badminton": "羽毛球", "table_tennis": "乒乓球",
        "tennis": "网球", "basketball": "篮球", "soccer": "足球", "dance": "舞蹈", "cross_training": "交叉训练",
        "preparation_and_recovery": "热身与恢复", "other": "其他训练"
    ]

    // Raw values from HKWorkoutActivityType.h. The desktop target remains independent of HealthKit.
    private static let healthKitTypes: [Int: String] = [
        1: "美式橄榄球", 2: "射箭", 3: "澳式足球", 4: "羽毛球", 5: "棒球", 6: "篮球", 7: "保龄球",
        8: "拳击", 9: "攀岩", 10: "板球", 11: "交叉训练", 12: "冰壶", 13: "骑行",
        14: "舞蹈", 15: "舞蹈训练", 16: "椭圆机", 17: "马术运动", 18: "击剑", 19: "钓鱼",
        20: "功能性力量训练", 21: "高尔夫球", 22: "体操", 23: "手球", 24: "徒步",
        25: "曲棍球", 26: "狩猎", 27: "长曲棍球", 28: "武术", 29: "身心训练",
        30: "混合代谢有氧", 31: "桨类运动", 32: "游戏活动", 33: "热身与恢复", 34: "短柄墙球",
        35: "划船", 36: "英式橄榄球", 37: "跑步", 38: "帆船", 39: "滑行运动", 40: "雪上运动",
        41: "足球", 42: "垒球", 43: "壁球", 44: "楼梯机", 45: "冲浪", 46: "游泳",
        47: "乒乓球", 48: "网球", 49: "田径", 50: "传统力量训练", 51: "排球", 52: "步行",
        53: "水中健身", 54: "水球", 55: "水上运动", 56: "摔跤", 57: "瑜伽",
        58: "把杆塑形", 59: "核心训练", 60: "越野滑雪", 61: "高山滑雪", 62: "柔韧训练",
        63: "高强度间歇训练", 64: "跳绳", 65: "踢拳", 66: "普拉提", 67: "单板滑雪",
        68: "爬楼", 69: "踏板训练", 70: "轮椅步行配速", 71: "轮椅跑步配速", 72: "太极",
        73: "混合有氧", 74: "手摇骑行", 75: "飞盘运动", 76: "健身游戏", 77: "心肺舞蹈",
        78: "社交舞", 79: "匹克球", 80: "放松拉伸", 82: "多项目运动", 83: "项目转换",
        84: "潜水", 2998: "休息", 2999: "团体运动", 3000: "其他训练"
    ]
}
