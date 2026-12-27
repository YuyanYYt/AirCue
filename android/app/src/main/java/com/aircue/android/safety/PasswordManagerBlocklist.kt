package com.aircue.android.safety

import java.util.Locale

/**
 * Verified Android sensitive package classification aligned with
 * `docs/android-research/04-android-oem-compat-and-permissions.md` §4.
 *
 * Security invariants:
 * - Never blanket-block `com.google.android.gms`, `com.huawei.hwid`, `com.heytap.usercenter`,
 *   or `com.oppo.usercenter`; escalate those only on `isPassword`, `isSecureWindow`,
 *   or sensitive cashier/credential/autofill activity markers.
 * - `2FAS` package name is verified as `com.twofasapp` (no dot).
 * - User-supplied custom blocklist entries are strictly additive.
 */
object PasswordManagerBlocklist {

    val HARD_BLOCK_PACKAGES: Set<String> = setOf(
        // Password managers & system credential vaults
        "com.agilebits.onepassword",
        "com.onepassword.android",
        "com.x8bit.bitwarden",
        "com.kunzisoft.keepass.free",
        "com.kunzisoft.keepass.pro",
        "keepass2android.keepass2android",
        "keepass2android.keepass2android_nonet",
        "com.android.keepass",
        "com.lastpass.lpandroid",
        "com.dashlane",
        "proton.android.pass",
        "com.callpod.android_apps.keeper",
        "com.nordpass.android.app.password.manager",
        "io.enpass.app",
        "com.google.android.apps.credentialmanager",
        "com.samsung.android.samsungpass",
        "com.samsung.android.samsungpassautofill",
        "com.samsung.android.authfw",
        "com.miui.passwords",
        "com.huawei.keychain",
        "com.vivo.cipherchain",
        "com.coloros.encryption",
        "com.android.keychain",
        "com.android.credentialmanager",
        // 2FA authenticators
        "com.google.android.apps.authenticator2",
        "com.azure.authenticator",
        "com.authy.authy",
        "com.twofasapp",
        "com.beemdevelopment.aegis",
        "com.duosecurity.duomobile",
        "io.ente.auth",
        "org.fedorahosted.freeotp",
        "com.yubico.yubioath",
        // Dedicated payment apps & digital RMB
        "com.eg.android.AlipayGphone",
        "com.unionpay",
        "com.paypal.android.p2pmobile",
        "cn.gov.pbc.dcep",
        "com.douyin.pay",
        "com.google.android.apps.walletnfcrel",
        // OEM wallets
        "com.samsung.android.spay",
        "com.huawei.wallet",
        "com.mipay.wallet",
        "com.vivo.wallet",
        "com.hihonor.wallet",
        "com.finshell.wallet",
        // Major banks
        "com.icbc",
        "com.chinamworld.main",
        "com.android.bankabc",
        "com.chinamworld.bocmbci",
        "com.bankcomm.Bankcomm",
        "com.yitong.mbank.psbc",
        "cmb.pb",
        "com.cib.cibmb",
        "com.cebbank.mobile.cemb",
        "cn.com.spdb.mobilebank.per",
        "com.pingan.paces.ccms",
        // Crypto wallets & exchanges
        "com.coinbase.android",
        "com.binance.dev",
        "io.metamask",
        "com.wallet.crypto.trustapp",
    ).map { it.lowercase(Locale.ROOT) }.toSet()

    val CONFIRM_OR_PAUSE_PACKAGES: Set<String> = setOf(
        "com.tencent.mm",
        "com.tencent.mobileqq",
        "com.taobao.taobao",
        "com.jingdong.app.mall",
        "com.sankuai.meituan",
        "com.xunmeng.pinduoduo",
        "com.ss.android.ugc.aweme",
    )

    val SYSTEM_SETTINGS_PACKAGES: Set<String> = setOf(
        "com.android.settings",
        "com.miui.securitycenter",
        "com.huawei.systemmanager",
        "com.coloros.safecenter",
        "com.oplus.safecenter",
        "com.vivo.permissionmanager",
        "com.samsung.android.lool",
    )

    /** Shared system account hosts that MUST NOT be blanket-blocked. */
    val SHARED_SYSTEM_ACCOUNT_HOSTS: Set<String> = setOf(
        "com.google.android.gms",
        "com.huawei.hwid",
        "com.heytap.usercenter",
        "com.oppo.usercenter",
    )

    private val SENSITIVE_ACTIVITY_MARKERS = listOf(
        "safepay",
        "cashier",
        "securekeyboard",
        "pininput",
        "paypwd",
        "tenpay",
        "wxpay",
        "remittance",
        "luckymoney",
        "hongbao",
        "redpacket",
        "checkstand",
        "wallet",
        "autofill",
        "credential",
        "biometric",
        "password",
        "收银台",
        "支付密码",
        "微信支付",
        "输入密码",
        "安全键盘",
        "免密支付",
    )

    private val HARD_BLOCK_APP_NAME_MARKERS = listOf(
        "1password",
        "bitwarden",
        "keepass",
        "lastpass",
        "dashlane",
        "proton pass",
        "enpass",
        "nordpass",
        "samsung pass",
        "authenticator",
        "authy",
        "2fas",
        "aegis",
        "duo mobile",
        "keychain",
        "钥匙串",
        "密码箱",
        "密码管理",
        "密码保险箱",
        "支付宝",
        "alipay",
        "抖音支付",
        "云闪付",
        "unionpay",
        "paypal",
        "数字人民币",
        "钱包",
        "wallet",
        "mipay",
        "samsung pay",
        "google wallet",
        "metamask",
        "binance",
        "coinbase",
        "trust wallet",
        "工商银行",
        "建设银行",
        "农业银行",
        "中国银行",
        "交通银行",
        "邮储银行",
        "招商银行",
        "兴业银行",
        "光大银行",
        "浦发银行",
        "平安口袋银行",
    )

    private fun matchesPackage(pkgLower: String, set: Set<String>): Boolean =
        set.any { pkgLower == it || pkgLower.startsWith("$it.") }

    fun evaluate(
        packageName: String,
        activityName: String = "",
        windowTitle: String = "",
        customHardBlockPackages: Set<String> = emptySet(),
    ): RiskPolicy {
        val pkg = packageName.trim().lowercase(Locale.ROOT)
        if (pkg.isEmpty()) return RiskPolicy.ALLOW

        val normalizedCustom = customHardBlockPackages.map { it.trim().lowercase(Locale.ROOT) }
            .filter { it.isNotEmpty() }.toSet()

        if (matchesPackage(pkg, HARD_BLOCK_PACKAGES) || matchesPackage(pkg, normalizedCustom)) {
            return RiskPolicy.HARD_BLOCK
        }

        val activityNorm = TextSecurity.normalizeForSecurity(activityName)
        val titleNorm = TextSecurity.normalizeForSecurity(windowTitle)
        val isSensitiveSubscreen = SENSITIVE_ACTIVITY_MARKERS.any {
            activityNorm.contains(it) || titleNorm.contains(it)
        }

        if (matchesPackage(pkg, CONFIRM_OR_PAUSE_PACKAGES)) {
            return if (isSensitiveSubscreen) RiskPolicy.HARD_BLOCK else RiskPolicy.CONFIRM_OR_PAUSE
        }

        if (matchesPackage(pkg, SHARED_SYSTEM_ACCOUNT_HOSTS)) {
            return if (isSensitiveSubscreen) RiskPolicy.HARD_BLOCK else RiskPolicy.ALLOW
        }

        return RiskPolicy.ALLOW
    }

    fun isHardBlockPackage(
        packageName: String,
        activityName: String = "",
        windowTitle: String = "",
        customHardBlockPackages: Set<String> = emptySet(),
    ): Boolean = evaluate(packageName, activityName, windowTitle, customHardBlockPackages) == RiskPolicy.HARD_BLOCK

    fun shouldDisableTimelineCache(
        packageName: String,
        activityName: String = "",
        windowTitle: String = "",
        customHardBlockPackages: Set<String> = emptySet(),
    ): Boolean {
        val policy = evaluate(packageName, activityName, windowTitle, customHardBlockPackages)
        return policy == RiskPolicy.HARD_BLOCK || policy == RiskPolicy.CONFIRM_OR_PAUSE
    }

    fun isSystemSettingsPackage(packageName: String): Boolean {
        val pkg = packageName.trim().lowercase(Locale.ROOT)
        return pkg.isNotEmpty() && matchesPackage(pkg, SYSTEM_SETTINGS_PACKAGES)
    }

    /** Matches either package ID or localized display name for `Activate(app)` / `Close(app)`. */
    fun isHardBlockedAppNameOrPackage(
        app: String,
        customHardBlockPackages: Set<String> = emptySet(),
    ): Boolean {
        val norm = TextSecurity.normalizeForSecurity(app).trim()
        if (norm.isEmpty()) return false
        if (isHardBlockPackage(norm, customHardBlockPackages = customHardBlockPackages)) {
            return true
        }
        return HARD_BLOCK_APP_NAME_MARKERS.any { norm.contains(it) }
    }
}
