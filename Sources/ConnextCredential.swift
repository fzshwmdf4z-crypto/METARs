import Foundation

/// Garmin Connext auth credential for the GDL 39 (`com.garmin.connext`).
///
/// This is the **app-embedded third-party credential** recovered from the public FltPlan Go APK
/// (Google-LVL-obfuscated `ConnextA` blobs, de-obfuscated offline — see docs/GDL39-Bonding-ECDH-notes.md).
/// It is not a personal secret; it identifies "a licensed Connext host app" to the device. The GDL 39
/// gates all data behind an MD5 challenge/response keyed by `token`; `e` (the 694-byte "GRM_SALT" blob)
/// is presented to the device during the auth exchange.
///
/// Kept in the repo intentionally so the working client is reproducible.
enum ConnextCredential {
    static let userId: UInt32 = 1

    /// 48-byte auth token (MD5 key for AUTH_RESPONSE = MD5(token ‖ challenge)).
    static let tokenHex =
        "8da161228987926a5225bb97604ef22a786d9ad718d85057cadebe54fcab53f9de3b069903429ad997250ff29a49a12a"

    /// 694-byte "GRM_SALT" licensing blob presented during auth.
    static let eHex =
        "47524d5f53414c54436d00000c030000cf0700009e07000069dfd33f1478250df8ad65beacb511c5f287d0256617f02c" +
        "990aa1c0dc7adb795f38f751d3d29c06678bcc8410872f5b54be7a989e1e90ec23c861a76fed03c0580aed08f3219826" +
        "b78fe4788b301b95d93bc92bc0e53a375310e3ce9d7150fe8dbaa893ef445877a9d40869e741ccbe347e2b69632c2dfd" +
        "9681c339a52bd52b1ef58fd0dde5d17324d9f1843c9e53bc0cdb05cd9b8e35b8e7a3abc3b68c1098f2f50c203384abff" +
        "7acf0818ee02354c707be53da95fffb756c0d3e8044be5729e4247eda5c6a2b048e52d74826ffda2cb7f456240895fe6" +
        "23b25fd5cd079837fa8d9ea376bbd2201aa9b3ec18cc94210630a4853e71786e454dba10a3649c03f6d79e59c00b8b57" +
        "59b5c71be6f81e11ede610e1ecb7de5e10408de8fa09277ddb8eda44f30b167dd3d032bcc39adf4811cff5ee3ea9d041" +
        "7637e35b5d29fb6f6bbccaba5f71f9d79b9764ce43249d832caf61ef0d6cf8f8bed7501aa8adde53990e08bc6b66bf09" +
        "8ae3574da93e3e8c581cd169097fc3e05e19be561358ebfd4a8a997a02f0ad61ca9680f1fbd5f4281abbc9975d066b8a" +
        "3bf8acaa4ca4d99249acc57285c7e5c8d24c22ca52ac730ff3ae657274bb1b1cb5160820c0c5f5775ab3b06d58bb3db4" +
        "caab2da433a3bb3412884781465118344133c9e9088fb42e3345b479519df9b1bae41c9f319eb5d1ea23ca4b80d97c56" +
        "7cf46918d66179f87e1c889f3906abf44bc9da2fd8093889c836f937396febc57632469494ff58879c048206c63a0595" +
        "70bf51110b980f1f57a168beaf568b69ddce0c10d953ab55ae8554260644897b88aa2ceb9e8f9e32a2de92b8e0c089b9" +
        "c149130e524aa695a4ef7c59ee304fc35db6842b74df0de0f0e6b9d1eca5d54f1d73f20c8d19bc4cc342346cdce6e13b" +
        "92a029a59e1cfb421a45ec580098ca487e6ba10a1619"

    static let token: [UInt8] = hexBytes(tokenHex)
    static let e: [UInt8] = hexBytes(eHex)

    static func hexBytes(_ h: String) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(h.count / 2)
        var hi: Character? = nil
        for c in h {
            if hi == nil { hi = c } else {
                out.append(UInt8(String([hi!, c]), radix: 16) ?? 0); hi = nil
            }
        }
        return out
    }
}
