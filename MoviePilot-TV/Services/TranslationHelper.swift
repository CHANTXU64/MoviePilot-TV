import Foundation
import os

/// 支持的语言环境
enum AppLanguage: String {
  case en = "en"
  case zhHans = "zh-Hans"  // 简体中文
  case zhHant = "zh-Hant"  // 繁体中文
}

struct TranslationHelper {
  /// 全局当前语言设置，默认为简体中文。
  /// 之后可以根据系统设置或用户偏好进行修改。
  /// 用锁保护读写：章节命名等非主线程路径会读它，接上语言设置后写和读可能同时发生。
  private nonisolated static let currentLanguageLock = OSAllocatedUnfairLock(initialState: AppLanguage.zhHans)
  nonisolated static var currentLanguage: AppLanguage {
    get { currentLanguageLock.withLock { $0 } }
    set { currentLanguageLock.withLock { $0 = newValue } }
  }

  // MARK: - 语言翻译

  // ISO 639-1
  private static let languageNames: [String: [AppLanguage: String]] = [
    "aa": [.zhHans: "阿法尔语", .en: "Afar", .zhHant: "阿法爾語"],
    "ab": [.zhHans: "阿布哈兹语", .en: "Abkhaz", .zhHant: "阿布哈茲語"],
    "ae": [.zhHans: "阿维斯陀语", .en: "Avestan", .zhHant: "阿維斯陀語"],
    "af": [.zhHans: "南非语", .en: "Afrikaans", .zhHant: "南非語"],
    "ak": [.zhHans: "阿坎语", .en: "Akan", .zhHant: "阿坎語"],
    "am": [.zhHans: "阿姆哈拉语", .en: "Amharic", .zhHant: "阿姆哈拉語"],
    "an": [.zhHans: "阿拉贡语", .en: "Aragonese", .zhHant: "阿拉貢語"],
    "ar": [.zhHans: "阿拉伯语", .en: "Arabic", .zhHant: "阿拉伯語"],
    "as": [.zhHans: "阿萨姆语", .en: "Assamese", .zhHant: "阿薩姆語"],
    "av": [.zhHans: "阿瓦尔语", .en: "Avaric", .zhHant: "阿瓦爾語"],
    "ay": [.zhHans: "艾马拉语", .en: "Aymara", .zhHant: "艾馬拉語"],
    "az": [.zhHans: "阿塞拜疆语", .en: "Azerbaijani", .zhHant: "亞塞拜然語"],
    "ba": [.zhHans: "巴什基尔语", .en: "Bashkir", .zhHant: "巴什基爾語"],
    "be": [.zhHans: "白俄罗斯语", .en: "Belarusian", .zhHant: "白俄羅斯語"],
    "bg": [.zhHans: "保加利亚语", .en: "Bulgarian", .zhHant: "保加利亞語"],
    "bh": [.zhHans: "比哈尔语", .en: "Bihari", .zhHant: "比哈爾語"],
    "bi": [.zhHans: "比斯拉马语", .en: "Bislama", .zhHant: "比斯拉馬語"],
    "bm": [.zhHans: "班巴拉语", .en: "Bambara", .zhHant: "班巴拉語"],
    "bn": [.zhHans: "孟加拉语", .en: "Bengali", .zhHant: "孟加拉語"],
    "bo": [.zhHans: "藏语", .en: "Tibetan", .zhHant: "藏語"],
    "br": [.zhHans: "布列塔尼语", .en: "Breton", .zhHant: "布列塔尼語"],
    "bs": [.zhHans: "波斯尼亚语", .en: "Bosnian", .zhHant: "波士尼亞語"],
    "ca": [.zhHans: "加泰隆语", .en: "Catalan", .zhHant: "加泰隆語"],
    "ce": [.zhHans: "车臣语", .en: "Chechen", .zhHant: "車臣語"],
    "ch": [.zhHans: "查莫罗语", .en: "Chamorro", .zhHant: "查莫羅語"],
    "cn": [.zhHans: "中文", .en: "Chinese", .zhHant: "中文"],
    "co": [.zhHans: "科西嘉语", .en: "Corsican", .zhHant: "科西嘉語"],
    "cr": [.zhHans: "克里语", .en: "Cree", .zhHant: "克里語"],
    "cs": [.zhHans: "捷克语", .en: "Czech", .zhHant: "捷克語"],
    "cu": [.zhHans: "古教会斯拉夫语", .en: "Old Church Slavonic", .zhHant: "古教會斯拉夫語"],
    "cv": [.zhHans: "楚瓦什语", .en: "Chuvash", .zhHant: "楚瓦什語"],
    "cy": [.zhHans: "威尔士语", .en: "Welsh", .zhHant: "威爾士語"],
    "da": [.zhHans: "丹麦语", .en: "Danish", .zhHant: "丹麥語"],
    "de": [.zhHans: "德语", .en: "German", .zhHant: "德語"],
    "dv": [.zhHans: "迪维西语", .en: "Divehi", .zhHant: "迪維西語"],
    "dz": [.zhHans: "不丹语", .en: "Dzongkha", .zhHant: "不丹語"],
    "ee": [.zhHans: "埃维语", .en: "Ewe", .zhHant: "埃維語"],
    "el": [.zhHans: "现代希腊语", .en: "Greek", .zhHant: "現代希臘語"],
    "en": [.zhHans: "英语", .en: "English", .zhHant: "英語"],
    "eo": [.zhHans: "世界语", .en: "Esperanto", .zhHant: "世界語"],
    "es": [.zhHans: "西班牙语", .en: "Spanish", .zhHant: "西班牙語"],
    "et": [.zhHans: "爱沙尼亚语", .en: "Estonian", .zhHant: "愛沙尼亞語"],
    "eu": [.zhHans: "巴斯克语", .en: "Basque", .zhHant: "巴斯克語"],
    "fa": [.zhHans: "波斯语", .en: "Persian", .zhHant: "波斯語"],
    "ff": [.zhHans: "富拉语", .en: "Fula", .zhHant: "富拉語"],
    "fi": [.zhHans: "芬兰语", .en: "Finnish", .zhHant: "芬蘭語"],
    "fj": [.zhHans: "斐济语", .en: "Fijian", .zhHant: "斐濟語"],
    "fo": [.zhHans: "法罗语", .en: "Faroese", .zhHant: "法羅語"],
    "fr": [.zhHans: "法语", .en: "French", .zhHant: "法語"],
    "fy": [.zhHans: "弗里西亚语", .en: "Western Frisian", .zhHant: "弗里西亞語"],
    "ga": [.zhHans: "爱尔兰语", .en: "Irish", .zhHant: "愛爾蘭語"],
    "gd": [.zhHans: "苏格兰盖尔语", .en: "Scottish Gaelic", .zhHant: "蘇格蘭蓋爾語"],
    "gl": [.zhHans: "加利西亚语", .en: "Galician", .zhHant: "加利西亞語"],
    "gn": [.zhHans: "瓜拉尼语", .en: "Guarani", .zhHant: "瓜拉尼語"],
    "gu": [.zhHans: "古吉拉特语", .en: "Gujarati", .zhHant: "古吉拉特語"],
    "gv": [.zhHans: "马恩岛语", .en: "Manx", .zhHant: "馬恩島語"],
    "ha": [.zhHans: "豪萨语", .en: "Hausa", .zhHant: "豪薩語"],
    "he": [.zhHans: "希伯来语", .en: "Hebrew", .zhHant: "希伯來語"],
    "hi": [.zhHans: "印地语", .en: "Hindi", .zhHant: "印地語"],
    "ho": [.zhHans: "希里莫图语", .en: "Hiri Motu", .zhHant: "希里莫圖語"],
    "hr": [.zhHans: "克罗地亚语", .en: "Croatian", .zhHant: "克羅埃西亞語"],
    "ht": [.zhHans: "海地克里奥尔语", .en: "Haitian", .zhHant: "海地克里奧爾語"],
    "hu": [.zhHans: "匈牙利语", .en: "Hungarian", .zhHant: "匈牙利語"],
    "hy": [.zhHans: "亚美尼亚语", .en: "Armenian", .zhHant: "亞美尼亞語"],
    "hz": [.zhHans: "赫雷罗语", .en: "Herero", .zhHant: "赫雷羅語"],
    "ia": [.zhHans: "因特语", .en: "Interlingua", .zhHant: "因特語"],
    "id": [.zhHans: "印尼语", .en: "Indonesian", .zhHant: "印尼語"],
    "ie": [.zhHans: "西方国际语", .en: "Interlingue", .zhHant: "西方國際語"],
    "ig": [.zhHans: "伊博语", .en: "Igbo", .zhHant: "伊博語"],
    "ii": [.zhHans: "四川彝语", .en: "Nuosu", .zhHant: "四川彝語"],
    "ik": [.zhHans: "伊努皮克语", .en: "Inupiaq", .zhHant: "伊努皮克語"],
    "io": [.zhHans: "伊多语", .en: "Ido", .zhHant: "伊多語"],
    "is": [.zhHans: "冰岛语", .en: "Icelandic", .zhHant: "冰島語"],
    "it": [.zhHans: "意大利语", .en: "Italian", .zhHant: "義大利語"],
    "iu": [.zhHans: "因纽特语", .en: "Inuktitut", .zhHant: "因紐特語"],
    "ja": [.zhHans: "日语", .en: "Japanese", .zhHant: "日語"],
    "jv": [.zhHans: "爪哇语", .en: "Javanese", .zhHant: "爪哇語"],
    "ka": [.zhHans: "格鲁吉亚语", .en: "Georgian", .zhHant: "格魯吉亞語"],
    "kg": [.zhHans: "刚果语", .en: "Kongo", .zhHant: "剛果語"],
    "ki": [.zhHans: "基库尤语", .en: "Kikuyu", .zhHant: "基庫尤語"],
    "kj": [.zhHans: "宽亚玛语", .en: "Kwanyama", .zhHant: "寬亞瑪語"],
    "kk": [.zhHans: "哈萨克语", .en: "Kazakh", .zhHant: "哈薩克語"],
    "kl": [.zhHans: "格陵兰语", .en: "Kalaallisut", .zhHant: "格陵蘭語"],
    "km": [.zhHans: "高棉语", .en: "Khmer", .zhHant: "高棉語"],
    "kn": [.zhHans: "卡纳达语", .en: "Kannada", .zhHant: "卡納達語"],
    "ko": [.zhHans: "韩语", .en: "Korean", .zhHant: "韓語"],
    "kr": [.zhHans: "卡努里语", .en: "Kanuri", .zhHant: "卡努里語"],
    "ks": [.zhHans: "克什米尔语", .en: "Kashmiri", .zhHant: "克什米爾語"],
    "ku": [.zhHans: "库尔德语", .en: "Kurdish", .zhHant: "庫爾德語"],
    "kv": [.zhHans: "科米语", .en: "Komi", .zhHant: "科米語"],
    "kw": [.zhHans: "康沃尔语", .en: "Cornish", .zhHant: "康瓦爾語"],
    "ky": [.zhHans: "吉尔吉斯语", .en: "Kyrgyz", .zhHant: "吉爾吉斯語"],
    "la": [.zhHans: "拉丁语", .en: "Latin", .zhHant: "拉丁語"],
    "lb": [.zhHans: "卢森堡语", .en: "Luxembourgish", .zhHant: "盧森堡語"],
    "lg": [.zhHans: "卢干达语", .en: "Ganda", .zhHant: "盧干達語"],
    "li": [.zhHans: "林堡语", .en: "Limburgish", .zhHant: "林堡語"],
    "ln": [.zhHans: "林加拉语", .en: "Lingala", .zhHant: "林加拉語"],
    "lo": [.zhHans: "老挝语", .en: "Lao", .zhHant: "寮國語"],
    "lt": [.zhHans: "立陶宛语", .en: "Lithuanian", .zhHant: "立陶宛語"],
    "lu": [.zhHans: "卢巴语", .en: "Luba-Katanga", .zhHant: "盧巴語"],
    "lv": [.zhHans: "拉脱维亚语", .en: "Latvian", .zhHant: "拉脫維亞語"],
    "mg": [.zhHans: "马达加斯加语", .en: "Malagasy", .zhHant: "馬達加斯加語"],
    "mh": [.zhHans: "马绍尔语", .en: "Marshallese", .zhHant: "馬紹爾語"],
    "mi": [.zhHans: "毛利语", .en: "Māori", .zhHant: "毛利語"],
    "mk": [.zhHans: "马其顿语", .en: "Macedonian", .zhHant: "馬其頓語"],
    "ml": [.zhHans: "马拉雅拉姆语", .en: "Malayalam", .zhHant: "馬拉雅拉姆語"],
    "mn": [.zhHans: "蒙古语", .en: "Mongolian", .zhHant: "蒙古語"],
    "mo": [.zhHans: "摩尔达维亚语", .en: "Moldovan", .zhHant: "摩爾達維亞語"],
    "mr": [.zhHans: "马拉地语", .en: "Marathi", .zhHant: "馬拉地語"],
    "ms": [.zhHans: "马来语", .en: "Malay", .zhHant: "馬來語"],
    "mt": [.zhHans: "马耳他语", .en: "Maltese", .zhHant: "馬爾他語"],
    "my": [.zhHans: "缅甸语", .en: "Burmese", .zhHant: "緬甸語"],
    "na": [.zhHans: "瑙鲁语", .en: "Nauru", .zhHant: "諾魯語"],
    "nb": [.zhHans: "书面挪威语", .en: "Norwegian Bokmål", .zhHant: "書面挪威語"],
    "nd": [.zhHans: "北恩德贝莱语", .en: "Northern Ndebele", .zhHant: "北恩德貝萊語"],
    "ne": [.zhHans: "尼泊尔语", .en: "Nepali", .zhHant: "尼泊爾語"],
    "ng": [.zhHans: "恩敦加语", .en: "Ndonga", .zhHant: "恩敦加語"],
    "nl": [.zhHans: "荷兰语", .en: "Dutch", .zhHant: "荷蘭語"],
    "nn": [.zhHans: "新挪威语", .en: "Norwegian Nynorsk", .zhHant: "新挪威語"],
    "no": [.zhHans: "挪威语", .en: "Norwegian", .zhHant: "挪威語"],
    "nr": [.zhHans: "南恩德贝莱语", .en: "Southern Ndebele", .zhHant: "南恩德貝萊語"],
    "nv": [.zhHans: "纳瓦霍语", .en: "Navajo", .zhHant: "納瓦霍語"],
    "ny": [.zhHans: "尼扬贾语", .en: "Chichewa", .zhHant: "尼揚賈語"],
    "oc": [.zhHans: "奥克语", .en: "Occitan", .zhHant: "奧克語"],
    "oj": [.zhHans: "奥杰布瓦语", .en: "Ojibwe", .zhHant: "奧杰布瓦語"],
    "om": [.zhHans: "奥罗莫语", .en: "Oromo", .zhHant: "奧羅莫語"],
    "or": [.zhHans: "奥里亚语", .en: "Oriya", .zhHant: "奧里亞語"],
    "os": [.zhHans: "奥塞梯语", .en: "Ossetian", .zhHant: "奧塞提語"],
    "pa": [.zhHans: "旁遮普语", .en: "Panjabi", .zhHant: "旁遮普語"],
    "pi": [.zhHans: "巴利语", .en: "Pāli", .zhHant: "巴利語"],
    "pl": [.zhHans: "波兰语", .en: "Polish", .zhHant: "波蘭語"],
    "ps": [.zhHans: "普什图语", .en: "Pashto", .zhHant: "普什圖語"],
    "pt": [.zhHans: "葡萄牙语", .en: "Portuguese", .zhHant: "葡萄牙語"],
    "qu": [.zhHans: "克丘亚语", .en: "Quechua", .zhHant: "克丘亞語"],
    "rm": [.zhHans: "罗曼什语", .en: "Romansh", .zhHant: "羅曼什語"],
    "rn": [.zhHans: "基隆迪语", .en: "Kirundi", .zhHant: "基隆迪語"],
    "ro": [.zhHans: "罗马尼亚语", .en: "Romanian", .zhHant: "羅馬尼亞語"],
    "ru": [.zhHans: "俄语", .en: "Russian", .zhHant: "俄語"],
    "rw": [.zhHans: "卢旺达语", .en: "Kinyarwanda", .zhHant: "盧安達語"],
    "sa": [.zhHans: "梵语", .en: "Sanskrit", .zhHant: "梵語"],
    "sc": [.zhHans: "撒丁语", .en: "Sardinian", .zhHant: "撒丁語"],
    "sd": [.zhHans: "信德语", .en: "Sindhi", .zhHant: "信德語"],
    "se": [.zhHans: "北萨米语", .en: "Northern Sami", .zhHant: "北薩米語"],
    "sg": [.zhHans: "桑戈语", .en: "Sango", .zhHant: "桑戈語"],
    "sh": [.zhHans: "塞尔维亚-克罗地亚语", .en: "Serbo-Croatian", .zhHant: "塞爾維亞-克羅埃西亞語"],
    "si": [.zhHans: "僧伽罗语", .en: "Sinhala", .zhHant: "僧伽羅語"],
    "sk": [.zhHans: "斯洛伐克语", .en: "Slovak", .zhHant: "斯洛伐克語"],
    "sl": [.zhHans: "斯洛文尼亚语", .en: "Slovenian", .zhHant: "斯洛維尼亞語"],
    "sm": [.zhHans: "萨摩亚语", .en: "Samoan", .zhHant: "薩摩亞語"],
    "sn": [.zhHans: "修纳语", .en: "Shona", .zhHant: "修納語"],
    "so": [.zhHans: "索马里语", .en: "Somali", .zhHant: "索馬利語"],
    "sq": [.zhHans: "阿尔巴尼亚语", .en: "Albanian", .zhHant: "阿爾巴尼亞語"],
    "sr": [.zhHans: "塞尔维亚语", .en: "Serbian", .zhHant: "塞爾維亞語"],
    "ss": [.zhHans: "斯威士语", .en: "Swati", .zhHant: "斯威士語"],
    "st": [.zhHans: "塞索托语", .en: "Southern Sotho", .zhHant: "塞索托語"],
    "su": [.zhHans: "巽他语", .en: "Sundanese", .zhHant: "巽他語"],
    "sv": [.zhHans: "瑞典语", .en: "Swedish", .zhHant: "瑞典語"],
    "sw": [.zhHans: "斯瓦希里语", .en: "Swahili", .zhHant: "史瓦希里語"],
    "ta": [.zhHans: "泰米尔语", .en: "Tamil", .zhHant: "坦米爾語"],
    "te": [.zhHans: "泰卢固语", .en: "Telugu", .zhHant: "泰盧固語"],
    "tg": [.zhHans: "塔吉克语", .en: "Tajik", .zhHant: "塔吉克語"],
    "th": [.zhHans: "泰语", .en: "Thai", .zhHant: "泰語"],
    "ti": [.zhHans: "提格雷尼亚语", .en: "Tigrinya", .zhHant: "提格雷尼亞語"],
    "tk": [.zhHans: "土库曼语", .en: "Turkmen", .zhHant: "土庫曼語"],
    "tl": [.zhHans: "他加禄语", .en: "Tagalog", .zhHant: "他加祿語"],
    "tn": [.zhHans: "茨瓦纳语", .en: "Tswana", .zhHant: "茨瓦納語"],
    "to": [.zhHans: "汤加语", .en: "Tonga", .zhHant: "東加語"],
    "tr": [.zhHans: "土耳其语", .en: "Turkish", .zhHant: "土耳其語"],
    "ts": [.zhHans: "宗加语", .en: "Tsonga", .zhHant: "宗加語"],
    "tt": [.zhHans: "塔塔尔语", .en: "Tatar", .zhHant: "韃靼語"],
    "tw": [.zhHans: "特威语", .en: "Twi", .zhHant: "特威語"],
    "ty": [.zhHans: "塔希提语", .en: "Tahitian", .zhHant: "塔希提語"],
    "ug": [.zhHans: "维吾尔语", .en: "Uyghur", .zhHant: "維吾爾語"],
    "uk": [.zhHans: "乌克兰语", .en: "Ukrainian", .zhHant: "烏克蘭語"],
    "ur": [.zhHans: "乌尔都语", .en: "Urdu", .zhHant: "烏爾都語"],
    "uz": [.zhHans: "乌兹别克语", .en: "Uzbek", .zhHant: "烏茲別克語"],
    "ve": [.zhHans: "文达语", .en: "Venda", .zhHant: "文達語"],
    "vi": [.zhHans: "越南语", .en: "Vietnamese", .zhHant: "越南語"],
    "vo": [.zhHans: "沃拉普克语", .en: "Volapük", .zhHant: "沃拉普克語"],
    "wa": [.zhHans: "瓦隆语", .en: "Walloon", .zhHant: "瓦隆語"],
    "wo": [.zhHans: "沃洛夫语", .en: "Wolof", .zhHant: "沃洛夫語"],
    "xh": [.zhHans: "科萨语", .en: "Xhosa", .zhHant: "科薩語"],
    "yi": [.zhHans: "依地语", .en: "Yiddish", .zhHant: "依地語"],
    "yo": [.zhHans: "约鲁巴语", .en: "Yoruba", .zhHant: "約魯巴語"],
    "za": [.zhHans: "壮语", .en: "Zhuang", .zhHant: "壯語"],
    "zh": [.zhHans: "中文", .en: "Chinese", .zhHant: "中文"],
    "zu": [.zhHans: "祖鲁语", .en: "Zulu", .zhHant: "祖魯語"],
  ]

  // MARK: - 国家/地区翻译

  // ISO 3166-1
  private static let countryNames: [String: [AppLanguage: String]] = [
    "AF": [.en: "Afghanistan", .zhHant: "阿富汗", .zhHans: "阿富汗"],
    "AX": [.en: "Åland Islands", .zhHant: "奧蘭", .zhHans: "奥兰"],
    "AL": [.en: "Albania", .zhHant: "阿爾巴尼亞", .zhHans: "阿尔巴尼亚"],
    "DZ": [.en: "Algeria", .zhHant: "阿爾及利亞", .zhHans: "阿尔及利亚"],
    "AS": [.en: "American Samoa", .zhHant: "美屬薩摩亞", .zhHans: "美属萨摩亚"],
    "AD": [.en: "Andorra", .zhHant: "安道爾", .zhHans: "安道尔"],
    "AO": [.en: "Angola", .zhHant: "安哥拉", .zhHans: "安哥拉"],
    "AI": [.en: "Anguilla", .zhHant: "安圭拉", .zhHans: "安圭拉"],
    "AQ": [.en: "Antarctica", .zhHant: "南極洲", .zhHans: "南极洲"],
    "AG": [.en: "Antigua and Barbuda", .zhHant: "安地卡及巴布達", .zhHans: "安提瓜和巴布达"],
    "AR": [.en: "Argentina", .zhHant: "阿根廷", .zhHans: "阿根廷"],
    "AM": [.en: "Armenia", .zhHant: "亞美尼亞", .zhHans: "亚美尼亚"],
    "AW": [.en: "Aruba", .zhHant: "阿魯巴", .zhHans: "阿鲁巴"],
    "AU": [.en: "Australia", .zhHant: "澳洲", .zhHans: "澳大利亚"],
    "AT": [.en: "Austria", .zhHant: "奧地利", .zhHans: "奥地利"],
    "AZ": [.en: "Azerbaijan", .zhHant: "亞塞拜然", .zhHans: "阿塞拜疆"],
    "BS": [.en: "Bahamas", .zhHant: "巴哈馬", .zhHans: "巴哈马"],
    "BH": [.en: "Bahrain", .zhHant: "巴林", .zhHans: "巴林"],
    "BD": [.en: "Bangladesh", .zhHant: "孟加拉", .zhHans: "孟加拉国"],
    "BB": [.en: "Barbados", .zhHant: "巴貝多", .zhHans: "巴巴多斯"],
    "BY": [.en: "Belarus", .zhHant: "白俄羅斯", .zhHans: "白俄罗斯"],
    "BE": [.en: "Belgium", .zhHant: "比利時", .zhHans: "比利时"],
    "BZ": [.en: "Belize", .zhHant: "貝里斯", .zhHans: "伯利兹"],
    "BJ": [.en: "Benin", .zhHant: "貝南", .zhHans: "贝宁"],
    "BM": [.en: "Bermuda", .zhHant: "百慕達", .zhHans: "百慕大"],
    "BT": [.en: "Bhutan", .zhHant: "不丹", .zhHans: "不丹"],
    "BO": [.en: "Bolivia, Plurinational State of", .zhHant: "玻利維亞", .zhHans: "玻利维亚"],
    "BQ": [.en: "Bonaire, Sint Eustatius and Saba", .zhHant: "荷蘭加勒比區", .zhHans: "荷兰加勒比区"],
    "BA": [.en: "Bosnia and Herzegovina", .zhHant: "波士尼亞與赫塞哥維納", .zhHans: "波黑"],
    "BW": [.en: "Botswana", .zhHant: "波札那", .zhHans: "博茨瓦纳"],
    "BV": [.en: "Bouvet Island", .zhHant: "布韋島", .zhHans: "布韦岛"],
    "BR": [.en: "Brazil", .zhHant: "巴西", .zhHans: "巴西"],
    "IO": [.en: "British Indian Ocean Territory", .zhHant: "英屬印度洋領地", .zhHans: "英属印度洋领地"],
    "BN": [.en: "Brunei Darussalam", .zhHant: "汶萊", .zhHans: "文莱"],
    "BG": [.en: "Bulgaria", .zhHant: "保加利亞", .zhHans: "保加利亚"],
    "BF": [.en: "Burkina Faso", .zhHant: "布吉納法索", .zhHans: "布基纳法索"],
    "BI": [.en: "Burundi", .zhHant: "蒲隆地", .zhHans: "布隆迪"],
    "CV": [.en: "Cabo Verde", .zhHant: "維德角", .zhHans: "佛得角"],
    "KH": [.en: "Cambodia", .zhHant: "柬埔寨", .zhHans: "柬埔寨"],
    "CM": [.en: "Cameroon", .zhHant: "喀麥隆", .zhHans: "喀麦隆"],
    "CA": [.en: "Canada", .zhHant: "加拿大", .zhHans: "加拿大"],
    "KY": [.en: "Cayman Islands", .zhHant: "開曼群島", .zhHans: "开曼群岛"],
    "CF": [.en: "Central African Republic", .zhHant: "中非", .zhHans: "中非"],
    "TD": [.en: "Chad", .zhHant: "查德", .zhHans: "乍得"],
    "CL": [.en: "Chile", .zhHant: "智利", .zhHans: "智利"],
    "CN": [.en: "China", .zhHant: "中國", .zhHans: "中国"],
    "CX": [.en: "Christmas Island", .zhHant: "聖誕島", .zhHans: "圣诞岛"],
    "CC": [.en: "Cocos (Keeling) Islands", .zhHant: "科科斯（基林）群島", .zhHans: "科科斯（基林）群岛"],
    "CO": [.en: "Colombia", .zhHant: "哥倫比亞", .zhHans: "哥伦比亚"],
    "KM": [.en: "Comoros", .zhHant: "葛摩", .zhHans: "科摩罗"],
    "CG": [.en: "Congo", .zhHant: "剛果共和國", .zhHans: "刚果共和国"],
    "CD": [.en: "Congo, Democratic Republic of the", .zhHant: "剛果民主共和國", .zhHans: "刚果民主共和国"],
    "CK": [.en: "Cook Islands", .zhHant: "庫克群島", .zhHans: "库克群岛"],
    "CR": [.en: "Costa Rica", .zhHant: "哥斯大黎加", .zhHans: "哥斯达黎加"],
    "CI": [.en: "Côte d'Ivoire", .zhHant: "象牙海岸", .zhHans: "科特迪瓦"],
    "HR": [.en: "Croatia", .zhHant: "克羅埃西亞", .zhHans: "克罗地亚"],
    "CU": [.en: "Cuba", .zhHant: "古巴", .zhHans: "古巴"],
    "CW": [.en: "Curaçao", .zhHant: "古拉索", .zhHans: "库拉索"],
    "CY": [.en: "Cyprus", .zhHant: "賽普勒斯", .zhHans: "塞浦路斯"],
    "CZ": [.en: "Czechia", .zhHant: "捷克", .zhHans: "捷克"],
    "DK": [.en: "Denmark", .zhHant: "丹麥", .zhHans: "丹麦"],
    "DJ": [.en: "Djibouti", .zhHant: "吉布地", .zhHans: "吉布提"],
    "DM": [.en: "Dominica", .zhHant: "多米尼克", .zhHans: "多米尼克"],
    "DO": [.en: "Dominican Republic", .zhHant: "多明尼加", .zhHans: "多米尼加"],
    "EC": [.en: "Ecuador", .zhHant: "厄瓜多", .zhHans: "厄瓜多尔"],
    "EG": [.en: "Egypt", .zhHant: "埃及", .zhHans: "埃及"],
    "SV": [.en: "El Salvador", .zhHant: "薩爾瓦多", .zhHans: "萨尔瓦多"],
    "GQ": [.en: "Equatorial Guinea", .zhHant: "赤道幾內亞", .zhHans: "赤道几内亚"],
    "ER": [.en: "Eritrea", .zhHant: "厄利垂亞", .zhHans: "厄立特里亚"],
    "EE": [.en: "Estonia", .zhHant: "愛沙尼亞", .zhHans: "爱沙尼亚"],
    "SZ": [.en: "Eswatini", .zhHant: "史瓦帝尼", .zhHans: "斯威士兰"],
    "ET": [.en: "Ethiopia", .zhHant: "衣索比亞", .zhHans: "埃塞俄比亚"],
    "FK": [.en: "Falkland Islands (Malvinas)", .zhHant: "福克蘭群島", .zhHans: "福克兰群岛"],
    "FO": [.en: "Faroe Islands", .zhHant: "法羅群島", .zhHans: "法罗群岛"],
    "FJ": [.en: "Fiji", .zhHant: "斐濟", .zhHans: "斐济"],
    "FI": [.en: "Finland", .zhHant: "芬蘭", .zhHans: "芬兰"],
    "FR": [.en: "France", .zhHant: "法國", .zhHans: "法国"],
    "GF": [.en: "French Guiana", .zhHant: "法屬圭亞那", .zhHans: "法属圭亚那"],
    "PF": [.en: "French Polynesia", .zhHant: "法屬玻里尼西亞", .zhHans: "法属波利尼西亚"],
    "TF": [.en: "French Southern Territories", .zhHant: "法屬南部和南極領地", .zhHans: "法属南部和南极领地"],
    "GA": [.en: "Gabon", .zhHant: "加彭", .zhHans: "加蓬"],
    "GM": [.en: "Gambia", .zhHant: "甘比亞", .zhHans: "冈比亚"],
    "GE": [.en: "Georgia", .zhHant: "喬治亞", .zhHans: "格鲁吉亚"],
    "DE": [.en: "Germany", .zhHant: "德國", .zhHans: "德国"],
    "GH": [.en: "Ghana", .zhHant: "迦納", .zhHans: "加纳"],
    "GI": [.en: "Gibraltar", .zhHant: "直布羅陀", .zhHans: "直布罗陀"],
    "GR": [.en: "Greece", .zhHant: "希臘", .zhHans: "希腊"],
    "GL": [.en: "Greenland", .zhHant: "格陵蘭", .zhHans: "格陵兰"],
    "GD": [.en: "Grenada", .zhHant: "格瑞那達", .zhHans: "格林纳达"],
    "GP": [.en: "Guadeloupe", .zhHant: "瓜地洛普", .zhHans: "瓜德罗普"],
    "GU": [.en: "Guam", .zhHant: "關島", .zhHans: "关岛"],
    "GT": [.en: "Guatemala", .zhHant: "瓜地馬拉", .zhHans: "危地马拉"],
    "GG": [.en: "Guernsey", .zhHant: "根西", .zhHans: "根西"],
    "GN": [.en: "Guinea", .zhHant: "幾內亞", .zhHans: "几内亚"],
    "GW": [.en: "Guinea-Bissau", .zhHant: "幾內亞比索", .zhHans: "几内亚比绍"],
    "GY": [.en: "Guyana", .zhHant: "蓋亞那", .zhHans: "圭亚那"],
    "HT": [.en: "Haiti", .zhHant: "海地", .zhHans: "海地"],
    "HM": [.en: "Heard Island and McDonald Islands", .zhHant: "赫德島和麥克唐納群島", .zhHans: "赫德岛和麦克唐纳群岛"],
    "VA": [.en: "Holy See", .zhHant: "梵蒂岡", .zhHans: "梵蒂冈"],
    "HN": [.en: "Honduras", .zhHant: "宏都拉斯", .zhHans: "洪都拉斯"],
    "HK": [.en: "Hong Kong", .zhHant: "香港", .zhHans: "香港"],
    "HU": [.en: "Hungary", .zhHant: "匈牙利", .zhHans: "匈牙利"],
    "IS": [.en: "Iceland", .zhHant: "冰島", .zhHans: "冰岛"],
    "IN": [.en: "India", .zhHant: "印度", .zhHans: "印度"],
    "ID": [.en: "Indonesia", .zhHant: "印度尼西亞", .zhHans: "印度尼西亚"],
    "IR": [.en: "Iran, Islamic Republic of", .zhHant: "伊朗", .zhHans: "伊朗"],
    "IQ": [.en: "Iraq", .zhHant: "伊拉克", .zhHans: "伊拉克"],
    "IE": [.en: "Ireland", .zhHant: "愛爾蘭", .zhHans: "爱尔兰"],
    "IM": [.en: "Isle of Man", .zhHant: "曼島", .zhHans: "马恩岛"],
    "IL": [.en: "Israel", .zhHant: "以色列", .zhHans: "以色列"],
    "IT": [.en: "Italy", .zhHant: "義大利", .zhHans: "意大利"],
    "JM": [.en: "Jamaica", .zhHant: "牙買加", .zhHans: "牙买加"],
    "JP": [.en: "Japan", .zhHant: "日本", .zhHans: "日本"],
    "JE": [.en: "Jersey", .zhHant: "澤西", .zhHans: "泽西"],
    "JO": [.en: "Jordan", .zhHant: "約旦", .zhHans: "约旦"],
    "KZ": [.en: "Kazakhstan", .zhHant: "哈薩克", .zhHans: "哈萨克斯坦"],
    "KE": [.en: "Kenya", .zhHant: "肯亞", .zhHans: "肯尼亚"],
    "KI": [.en: "Kiribati", .zhHant: "吉里巴斯", .zhHans: "基里巴斯"],
    "KP": [.en: "Korea, Democratic People's Republic of", .zhHant: "北韓", .zhHans: "朝鲜"],
    "KR": [.en: "Korea, Republic of", .zhHant: "南韓", .zhHans: "韩国"],
    "KW": [.en: "Kuwait", .zhHant: "科威特", .zhHans: "科威特"],
    "KG": [.en: "Kyrgyzstan", .zhHant: "吉爾吉斯", .zhHans: "吉尔吉斯斯坦"],
    "LA": [.en: "Lao People's Democratic Republic", .zhHant: "寮國", .zhHans: "老挝"],
    "LV": [.en: "Latvia", .zhHant: "拉脫維亞", .zhHans: "拉脱维亚"],
    "LB": [.en: "Lebanon", .zhHant: "黎巴嫩", .zhHans: "黎巴嫩"],
    "LS": [.en: "Lesotho", .zhHant: "賴索托", .zhHans: "莱索托"],
    "LR": [.en: "Liberia", .zhHant: "賴比瑞亞", .zhHans: "利比里亚"],
    "LY": [.en: "Libya", .zhHant: "利比亞", .zhHans: "利比亚"],
    "LI": [.en: "Liechtenstein", .zhHant: "列支敦斯登", .zhHans: "列支敦士登"],
    "LT": [.en: "Lithuania", .zhHant: "立陶宛", .zhHans: "立陶宛"],
    "LU": [.en: "Luxembourg", .zhHant: "盧森堡", .zhHans: "卢森堡"],
    "MO": [.en: "Macao", .zhHant: "澳門", .zhHans: "澳门"],
    "MG": [.en: "Madagascar", .zhHant: "馬達加斯加", .zhHans: "马达加斯加"],
    "MW": [.en: "Malawi", .zhHant: "馬拉威", .zhHans: "马拉维"],
    "MY": [.en: "Malaysia", .zhHant: "馬來西亞", .zhHans: "马来西亚"],
    "MV": [.en: "Maldives", .zhHant: "馬爾地夫", .zhHans: "马尔代夫"],
    "ML": [.en: "Mali", .zhHant: "馬利", .zhHans: "马里"],
    "MT": [.en: "Malta", .zhHant: "馬爾他", .zhHans: "马耳他"],
    "MH": [.en: "Marshall Islands", .zhHant: "馬紹爾群島", .zhHans: "马绍尔群岛"],
    "MQ": [.en: "Martinique", .zhHant: "馬丁尼克", .zhHans: "马提尼克"],
    "MR": [.en: "Mauritania", .zhHant: "茅利塔尼亞", .zhHans: "毛里塔尼亚"],
    "MU": [.en: "Mauritius", .zhHant: "模里西斯", .zhHans: "毛里求斯"],
    "YT": [.en: "Mayotte", .zhHant: "馬約特", .zhHans: "马约特"],
    "MX": [.en: "Mexico", .zhHant: "墨西哥", .zhHans: "墨西哥"],
    "FM": [.en: "Micronesia, Federated States of", .zhHant: "密克羅尼西亞聯邦", .zhHans: "密克罗尼西亚联邦"],
    "MD": [.en: "Moldova, Republic of", .zhHant: "摩爾多瓦", .zhHans: "摩尔多瓦"],
    "MC": [.en: "Monaco", .zhHant: "摩納哥", .zhHans: "摩纳哥"],
    "MN": [.en: "Mongolia", .zhHant: "蒙古", .zhHans: "蒙古"],
    "ME": [.en: "Montenegro", .zhHant: "蒙特內哥羅", .zhHans: "黑山"],
    "MS": [.en: "Montserrat", .zhHant: "蒙特塞拉特", .zhHans: "蒙特塞拉特"],
    "MA": [.en: "Morocco", .zhHant: "摩洛哥", .zhHans: "摩洛哥"],
    "MZ": [.en: "Mozambique", .zhHant: "莫三比克", .zhHans: "莫桑比克"],
    "MM": [.en: "Myanmar", .zhHant: "緬甸", .zhHans: "缅甸"],
    "NA": [.en: "Namibia", .zhHant: "納米比亞", .zhHans: "纳米比亚"],
    "NR": [.en: "Nauru", .zhHant: "諾魯", .zhHans: "瑙鲁"],
    "NP": [.en: "Nepal", .zhHant: "尼泊爾", .zhHans: "尼泊尔"],
    "NL": [.en: "Netherlands", .zhHant: "荷蘭", .zhHans: "荷兰"],
    "NC": [.en: "New Caledonia", .zhHant: "新喀里多尼亞", .zhHans: "新喀里多尼亚"],
    "NZ": [.en: "New Zealand", .zhHant: "紐西蘭", .zhHans: "新西兰"],
    "NI": [.en: "Nicaragua", .zhHant: "尼加拉瓜", .zhHans: "尼加拉瓜"],
    "NE": [.en: "Niger", .zhHant: "尼日", .zhHans: "尼日尔"],
    "NG": [.en: "Nigeria", .zhHant: "奈及利亞", .zhHans: "尼日利亚"],
    "NU": [.en: "Niue", .zhHant: "紐埃", .zhHans: "纽埃"],
    "NF": [.en: "Norfolk Island", .zhHant: "諾福克島", .zhHans: "诺福克岛"],
    "MK": [.en: "North Macedonia", .zhHant: "北馬其頓", .zhHans: "北马其顿"],
    "MP": [.en: "Northern Mariana Islands", .zhHant: "北馬利安納群島", .zhHans: "北马里亚纳群岛"],
    "NO": [.en: "Norway", .zhHant: "挪威", .zhHans: "挪威"],
    "OM": [.en: "Oman", .zhHant: "阿曼", .zhHans: "阿曼"],
    "PK": [.en: "Pakistan", .zhHant: "巴基斯坦", .zhHans: "巴基斯坦"],
    "PW": [.en: "Palau", .zhHant: "帛琉", .zhHans: "帕劳"],
    "PS": [.en: "Palestine, State of", .zhHant: "巴勒斯坦", .zhHans: "巴勒斯坦"],
    "PA": [.en: "Panama", .zhHant: "巴拿馬", .zhHans: "巴拿马"],
    "PG": [.en: "Papua New Guinea", .zhHant: "巴布亞紐幾內亞", .zhHans: "巴布亚新几内亚"],
    "PY": [.en: "Paraguay", .zhHant: "巴拉圭", .zhHans: "巴拉圭"],
    "PE": [.en: "Peru", .zhHant: "秘魯", .zhHans: "秘鲁"],
    "PH": [.en: "Philippines", .zhHant: "菲律賓", .zhHans: "菲律宾"],
    "PN": [.en: "Pitcairn", .zhHant: "皮特凱恩群島", .zhHans: "皮特凯恩群岛"],
    "PL": [.en: "Poland", .zhHant: "波蘭", .zhHans: "波兰"],
    "PT": [.en: "Portugal", .zhHant: "葡萄牙", .zhHans: "葡萄牙"],
    "PR": [.en: "Puerto Rico", .zhHant: "波多黎各", .zhHans: "波多黎各"],
    "QA": [.en: "Qatar", .zhHant: "卡達", .zhHans: "卡塔尔"],
    "RE": [.en: "Réunion", .zhHant: "留尼旺", .zhHans: "留尼汪"],
    "RO": [.en: "Romania", .zhHant: "羅馬尼亞", .zhHans: "罗马尼亚"],
    "RU": [.en: "Russian Federation", .zhHant: "俄羅斯", .zhHans: "俄罗斯"],
    "RW": [.en: "Rwanda", .zhHant: "盧安達", .zhHans: "卢旺达"],
    "BL": [.en: "Saint Barthélemy", .zhHant: "聖巴瑟米", .zhHans: "圣巴泰勒米"],
    "SH": [
      .en: "Saint Helena, Ascension and Tristan da Cunha", .zhHant: "聖赫倫那、阿森松和特里斯坦-達庫尼亞",
      .zhHans: "圣赫勒拿、阿森松和特里斯坦-达库尼亚",
    ],
    "KN": [.en: "Saint Kitts and Nevis", .zhHant: "聖克里斯多福及尼維斯", .zhHans: "圣基茨和尼维斯"],
    "LC": [.en: "Saint Lucia", .zhHant: "聖露西亞", .zhHans: "圣卢西亚"],
    "MF": [.en: "Saint Martin (French part)", .zhHant: "法屬聖馬丁", .zhHans: "法属圣马丁"],
    "PM": [.en: "Saint Pierre and Miquelon", .zhHant: "聖皮埃與密克隆群島", .zhHans: "圣皮埃尔和密克隆"],
    "VC": [.en: "Saint Vincent and the Grenadines", .zhHant: "聖文森及格瑞那丁", .zhHans: "圣文森特和格林纳丁斯"],
    "WS": [.en: "Samoa", .zhHant: "薩摩亞", .zhHans: "萨摩亚"],
    "SM": [.en: "San Marino", .zhHant: "聖馬利諾", .zhHans: "圣马力诺"],
    "ST": [.en: "Sao Tome and Principe", .zhHant: "聖多美普林西比", .zhHans: "圣多美和普林西比"],
    "SA": [.en: "Saudi Arabia", .zhHant: "沙烏地阿拉伯", .zhHans: "沙特阿拉伯"],
    "SN": [.en: "Senegal", .zhHant: "塞內加爾", .zhHans: "塞内加尔"],
    "RS": [.en: "Serbia", .zhHant: "塞爾維亞", .zhHans: "塞尔维亚"],
    "SC": [.en: "Seychelles", .zhHant: "塞席爾", .zhHans: "塞舌尔"],
    "SL": [.en: "Sierra Leone", .zhHant: "獅子山", .zhHans: "塞拉利昂"],
    "SG": [.en: "Singapore", .zhHant: "新加坡", .zhHans: "新加坡"],
    "SX": [.en: "Sint Maarten (Dutch part)", .zhHant: "荷屬聖馬丁", .zhHans: "荷属圣马丁"],
    "SK": [.en: "Slovakia", .zhHant: "斯洛伐克", .zhHans: "斯洛伐克"],
    "SI": [.en: "Slovenia", .zhHant: "斯洛維尼亞", .zhHans: "斯洛文尼亚"],
    "SB": [.en: "Solomon Islands", .zhHant: "索羅門群島", .zhHans: "所罗门群岛"],
    "SO": [.en: "Somalia", .zhHant: "索馬利亞", .zhHans: "索马里"],
    "ZA": [.en: "South Africa", .zhHant: "南非", .zhHans: "南非"],
    "GS": [
      .en: "South Georgia and the South Sandwich Islands", .zhHant: "南喬治亞和南桑威奇群島",
      .zhHans: "南乔治亚和南桑威奇群岛",
    ],
    "SS": [.en: "South Sudan", .zhHant: "南蘇丹", .zhHans: "南苏丹"],
    "ES": [.en: "Spain", .zhHant: "西班牙", .zhHans: "西班牙"],
    "LK": [.en: "Sri Lanka", .zhHant: "斯里蘭卡", .zhHans: "斯里兰卡"],
    "SD": [.en: "Sudan", .zhHant: "蘇丹", .zhHans: "苏丹"],
    "SR": [.en: "Suriname", .zhHant: "蘇利南", .zhHans: "苏里南"],
    "SJ": [.en: "Svalbard and Jan Mayen", .zhHant: "斯瓦爾巴和揚馬延", .zhHans: "斯瓦尔巴和扬马延"],
    "SE": [.en: "Sweden", .zhHant: "瑞典", .zhHans: "瑞典"],
    "CH": [.en: "Switzerland", .zhHant: "瑞士", .zhHans: "瑞士"],
    "SY": [.en: "Syrian Arab Republic", .zhHant: "敘利亞", .zhHans: "叙利亚"],
    "TW": [.en: "Taiwan", .zhHant: "台灣", .zhHans: "台湾"],
    "TJ": [.en: "Tajikistan", .zhHant: "塔吉克", .zhHans: "塔吉克斯坦"],
    "TZ": [.en: "Tanzania, United Republic of", .zhHant: "坦尚尼亞", .zhHans: "坦桑尼亚"],
    "TH": [.en: "Thailand", .zhHant: "泰國", .zhHans: "泰国"],
    "TL": [.en: "Timor-Leste", .zhHant: "東帝汶", .zhHans: "东帝汶"],
    "TG": [.en: "Togo", .zhHant: "多哥", .zhHans: "多哥"],
    "TK": [.en: "Tokelau", .zhHant: "托克勞", .zhHans: "托克劳"],
    "TO": [.en: "Tonga", .zhHant: "東加", .zhHans: "汤加"],
    "TT": [.en: "Trinidad and Tobago", .zhHant: "千里達及托巴哥", .zhHans: "特立尼达和多巴哥"],
    "TN": [.en: "Tunisia", .zhHant: "突尼西亞", .zhHans: "突尼斯"],
    "TR": [.en: "Türkiye", .zhHant: "土耳其", .zhHans: "土耳其"],
    "TM": [.en: "Turkmenistan", .zhHant: "土庫曼", .zhHans: "土库曼斯坦"],
    "TC": [.en: "Turks and Caicos Islands", .zhHant: "特克斯與凱科斯群島", .zhHans: "特克斯和凯科斯群岛"],
    "TV": [.en: "Tuvalu", .zhHant: "吐瓦魯", .zhHans: "图瓦卢"],
    "UG": [.en: "Uganda", .zhHant: "烏干達", .zhHans: "乌干达"],
    "UA": [.en: "Ukraine", .zhHant: "烏克蘭", .zhHans: "乌克兰"],
    "AE": [.en: "United Arab Emirates", .zhHant: "阿聯", .zhHans: "阿联酋"],
    "GB": [
      .en: "United Kingdom of Great Britain and Northern Ireland", .zhHant: "英國", .zhHans: "英国",
    ],
    "US": [.en: "United States of America", .zhHant: "美國", .zhHans: "美国"],
    "UM": [.en: "United States Minor Outlying Islands", .zhHant: "美國本土外小島嶼", .zhHans: "美国本土外小岛屿"],
    "UY": [.en: "Uruguay", .zhHant: "烏拉圭", .zhHans: "乌拉圭"],
    "UZ": [.en: "Uzbekistan", .zhHant: "烏茲別克", .zhHans: "乌兹别克斯坦"],
    "VU": [.en: "Vanuatu", .zhHant: "萬那杜", .zhHans: "瓦努阿图"],
    "VE": [.en: "Venezuela, Bolivarian Republic of", .zhHant: "委內瑞拉", .zhHans: "委内瑞拉"],
    "VN": [.en: "Viet Nam", .zhHant: "越南", .zhHans: "越南"],
    "VG": [.en: "Virgin Islands (British)", .zhHant: "英屬維京群島", .zhHans: "英属维尔京群岛"],
    "VI": [.en: "Virgin Islands (U.S.)", .zhHant: "美屬維京群島", .zhHans: "美属维尔京群岛"],
    "WF": [.en: "Wallis and Futuna", .zhHant: "瓦利斯和富圖那", .zhHans: "瓦利斯和富图纳"],
    "EH": [.en: "Western Sahara", .zhHant: "西撒哈拉", .zhHans: "西撒哈拉"],
    "YE": [.en: "Yemen", .zhHant: "葉門", .zhHans: "也门"],
    "ZM": [.en: "Zambia", .zhHant: "尚比亞", .zhHans: "赞比亚"],
    "ZW": [.en: "Zimbabwe", .zhHant: "辛巴威", .zhHans: "津巴布韦"],
  ]

  // MARK: - 职位翻译

  /**
   获取单个职位 key 对应的本地化名称。
   - Parameter jobKey: 职位的英文 key (例如 "Director").
   - Returns: 根据 `currentLanguage` 设置返回对应的翻译，如果找不到则返回原始 key。
   */
  static func jobName(for jobKey: String) -> String {
    return jobTranslationMap[jobKey]?[currentLanguage] ?? jobKey
  }

  /**
   翻译包含一个或多个职位的字符串，例如 "Writer/Screenplay"。
   - Parameter jobString: 包含一个或多个职位 key 的字符串，以 "/" 分隔。
   - Returns: 翻译并用 "/" 连接好的字符串。
   - Note: 先经 `canonicalJobKeys(from:)` 规范化（清理空白/换行、大小写归一、丢弃空段），
     再在**翻译之后**去重 —— `Cinematography` 与 `Camera` 是不同的 key，却翻译成同一个
     显示名（"摄影"），只有在这一层去重才能避免卡片显示 "摄影/摄影"。
     同一去重也让「已翻译结果再次并入」不再叠加（"导演" + "Director" → "导演"）。
   */
  static func translateJobs(jobString: String) -> String {
    var seen = Set<String>()
    var translated: [String] = []
    for key in canonicalJobKeys(from: jobString) {
      let name = jobName(for: key)
      if name.isEmpty || !seen.insert(name).inserted {
        continue
      }
      translated.append(name)
    }
    return translated.joined(separator: "/")
  }

  // MARK: - 公共获取方法

  /**
   获取语言代码对应的本地化名称。
   - Parameter code: ISO 639-1 语言代码 (例如 "en", "zh").
   - Returns: 根据 `currentLanguage` 设置返回对应的翻译，如果找不到则返回原始代码；
     全为空白时返回空串（由 `MediaMetadataText` 统一丢弃，不进入显示行）。
   - Note: 查表前先清理空白/换行，带空白的代码不再绕过词表（同 F-041 的 key 归一）。
   */
  static func languageName(for code: String) -> String {
    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return languageNames[trimmed]?[currentLanguage] ?? trimmed
  }

  /**
   获取国家代码对应的本地化名称。
   - Parameter code: ISO 3166-1 国家代码 (例如 "US", "CN").
   - Returns: 根据 `currentLanguage` 设置返回对应的翻译，如果找不到则返回归一化后的代码；
     全为空白时返回空串。
   - Note: 查表前先清理空白/换行并统一大写；不扩展 alpha-3 或历史别名。
   */
  static func countryName(for code: String) -> String {
    let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !normalized.isEmpty else { return "" }
    return countryNames[normalized]?[currentLanguage] ?? normalized
  }

  /**
   获取 `ProductionCountry` 对象对应的本地化名称。
   它会优先使用 `iso_3166_1` 代码进行查找和翻译。
   - Parameter country: `ProductionCountry` 对象。
   - Returns: 根据 `currentLanguage` 设置返回对应的翻译。代码无法翻译时回退到 `country.name`；
     名称也缺失时**保留归一化后的未知 code**，不静默丢弃上游信息；两者都为空才返回空串。
   */
  static func countryName(for country: ProductionCountry) -> String {
    let code = country.iso_3166_1?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    if !code.isEmpty, let translatedName = countryNames[code]?[currentLanguage] {
      return translatedName
    }
    // 如果无法通过 code 翻译，则优先用 API 提供的 name 字段
    let name = country.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty ? code : name
  }

  // MARK: - 类型翻译

  private static let genreTranslations: [String: [AppLanguage: String]] = [
    "Sci-Fi & Fantasy": [.zhHans: "科幻 & 奇幻", .en: "Sci-Fi & Fantasy", .zhHant: "科幻 & 奇幻"],
    "War & Politics": [.zhHans: "战争 & 政治", .en: "War & Politics", .zhHant: "戰爭 & 政治"],
    "Action & Adventure": [.zhHans: "动作 & 冒险", .en: "Action & Adventure", .zhHant: "動作 & 冒險"],
  ]

  /**
   获取类型名称对应的本地化名称。
   - Parameter genreName: 数据源返回的类型名称 (例如 "Sci-Fi & Fantasy").
   - Returns: 根据 `currentLanguage` 设置返回对应的翻译；未知的非空名称**保真**返回（只做 trim）；
     全为空白时返回空串，由 `MediaMetadataText` 统一丢弃，不再拼出 `电影 · ` 这类尾随分隔符。
   */
  static func translateGenre(for genreName: String) -> String {
    let trimmed = genreName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return genreTranslations[trimmed]?[currentLanguage] ?? trimmed
  }

  // MARK: - 章节名翻译

  /// Emby/Jellyfin/Plex 与 mkvmerge 等给无标题章节的默认英文名是「Chapter N」（N 可能补零，如「Chapter 01」）。
  nonisolated private static let defaultChapterNameRegex = try? NSRegularExpression(
    pattern: "^Chapter\\s+0*(\\d+)$", options: [.caseInsensitive])

  /**
   把媒体服务器或文件自带的默认英文章节名（"Chapter 01" 等）本地化；真实章节名保真。
   - Returns: 按 `currentLanguage` 本地化的「章节 N」（简体）/「章節 N」（繁体）/「Chapter N」（英文）；
     非默认名只做 trim 原样返回；全为空白时返回空串。
   */
  nonisolated static func translateChapter(for name: String, numberOverride: Int? = nil) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    if let numberOverride, trimmed.wholeMatch(of: /章[节節]\s*\d+/) != nil {
      return chapterName(numberOverride)
    }
    let range = NSRange(trimmed.startIndex..., in: trimmed)
    guard let regex = defaultChapterNameRegex,
          let match = regex.firstMatch(in: trimmed, range: range),
          let numberRange = Range(match.range(at: 1), in: trimmed),
          let number = Int(trimmed[numberRange])
    else { return trimmed }
    return chapterName(numberOverride ?? number)
  }

  nonisolated static func chapterName(_ number: Int) -> String {
    switch currentLanguage {
    case .zhHans: return "章节 \(number)"
    case .zhHant: return "章節 \(number)"
    case .en: return "Chapter \(number)"
    }
  }
}
