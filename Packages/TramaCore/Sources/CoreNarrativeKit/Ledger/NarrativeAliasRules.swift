import CoreTextKit
import Foundation

/// 实体泛称词表与别名清洗规则：供账本归约与增量同步共用。
public enum NarrativeAliasRules {

    /// 高频无归属称谓与泛称词表：单独出现时不建独立档案，也不写入实体别名以防跨角色串线。
    public static let genericRoleTerms: Set<String> = [
        // 古风/武侠/宫廷称谓
        "师父", "师傅", "师兄", "师姐", "师弟", "师妹", "师叔", "师伯", "师尊", "掌门",
        "长老", "宗主", "堂主", "护法", "弟子", "掌柜", "掌事", "伙计", "账房", "小二",
        "店小二", "侍卫", "守卫", "护卫", "暗卫", "统领", "副将", "将军", "士兵", "校尉",
        "刺客", "杀手", "盗贼", "贼人", "黑衣人", "蒙面人", "白衣人", "青衣人", "道士",
        "和尚", "尼姑", "书生", "秀才", "大夫", "郎中", "船夫", "车夫", "丫鬟", "奴婢",
        "太监", "公公", "嬷嬷", "管事", "陛下", "殿下", "大人", "老爷", "夫人", "小姐",
        "公子", "姑娘", "少爷", "老者", "老人", "少年", "少女", "男子", "女子", "青年",
        "妇人", "路人", "旁人",
        // 亲属称谓
        "父亲", "母亲", "父皇", "母后", "爸爸", "妈妈", "爹", "娘", "爷爷", "奶奶",
        "外公", "外婆", "叔叔", "阿姨", "姑姑", "舅舅", "伯父", "伯母", "哥哥", "姐姐",
        "弟弟", "妹妹", "大哥", "大姐", "二哥", "二姐", "三哥", "三弟", "小妹", "表哥",
        "表姐", "表弟", "表妹", "堂哥", "堂姐", "堂弟", "堂妹", "丈夫", "妻子", "老公",
        "老婆", "儿子", "女儿", "孙子", "孙女",
        // 现代职场与社会身份
        "老师", "教授", "校长", "班主任", "同学", "同桌", "学长", "学姐", "学弟", "学妹",
        "医生", "护士", "院长", "警官", "警察", "队长", "局长", "科长", "主任", "经理",
        "主管", "秘书", "助理", "司机", "保安", "服务员", "老板", "老板娘", "房东", "律师",
        "法官", "记者", "教练", "船长", "机长",
        // 泛指人群与描述称呼
        "神秘人", "陌生人", "男人", "女人", "男孩", "女孩", "小孩", "孩子", "中年人",
        "中年男子", "中年女子", "年轻男子", "年轻女子", "众人", "大家", "所有人", "来人",
    ]

    /// 描述性修饰前缀 + 通用身份后缀组合（如「白衣少年」「年轻警官」「灰衣老者」）。
    private static let genericDescriptiveSuffixes: [String] = [
        "男子", "女子", "男人", "女人", "少年", "少女", "老者", "老人", "老头", "大叔",
        "大妈", "妇人", "青年", "黑衣人", "蒙面人", "侍卫", "护卫", "守卫", "士兵",
        "路人", "刺客", "杀手", "警官", "警察", "医生", "护士", "老师", "服务员", "保安",
        "司机", "老板", "掌柜", "小二", "伙计", "弟子", "长老", "丫鬟", "太监", "和尚", "道士",
    ]

    private static let genericDescriptivePrefixes: [String] = [
        "黑衣", "白衣", "青衣", "红衣", "灰衣", "蓝衣", "紫衣", "锦衣", "布衣", "蒙面",
        "年轻", "中年", "年迈", "老迈", "陌生", "神秘", "高大", "瘦削", "矮胖", "持剑",
        "佩刀", "带刀", "领头", "为首", "守门", "巡逻", "值守", "对面", "身旁", "角落",
        "穿黑衣的", "穿白衣的", "戴面具的", "蒙着面的",
    ]

    private static let pronounTerms: Set<String> = [
        "他", "她", "它", "我", "你", "您", "他们", "她们", "它们", "我们", "你们", "众人",
        "这人", "那人", "此人", "对方", "来者",
    ]

    private static let singleCharTitleTerms: Set<String> = [
        "哥", "姐", "弟", "妹", "叔", "姨", "伯", "爷", "奶", "爹", "娘", "总", "老", "小",
    ]

    public static func isGenericRoleTerm(_ text: String) -> Bool {
        let key = NarrativeText.normalizeName(text)
        guard !key.isEmpty else { return true }
        if genericRoleTerms.contains(key) || pronounTerms.contains(key) || singleCharTitleTerms.contains(key) {
            return true
        }
        if key.count <= 8 {
            for prefix in genericDescriptivePrefixes where key.hasPrefix(prefix) {
                let tail = String(key.dropFirst(prefix.count))
                if genericDescriptiveSuffixes.contains(tail) || genericRoleTerms.contains(tail) {
                    return true
                }
            }
        }
        return false
    }

    /// 过滤空串、主名本身与无归属泛称，并按归一化键保序去重。
    public static func sanitizedAliases(_ aliases: [String], canonicalName: String) -> [String] {
        let canonicalKey = NarrativeText.normalizeName(canonicalName)
        var seen: Set<String> = canonicalKey.isEmpty ? [] : [canonicalKey]
        var result: [String] = []
        for raw in aliases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = NarrativeText.normalizeName(trimmed)
            guard !key.isEmpty,
                  !isGenericRoleTerm(trimmed),
                  seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
