"""Derive the GDL 39 Connext auth credential (user_id/token/E) from the APK.

Reproduces the FltPlan Go app's own ConnextA + AesObfuscator (Google LVL-style
PKCS#12-PBKDF-SHA1 + AES/CBC) to recover the app-embedded interop credential used
to answer the device's AUTH_CHALLENGE. This is for interoperating with a GDL 39
you own, to read your own flight data. It reads classes4.dex (from the decompiled
APK) and writes the derived values to C:\\Users\\tom\\gdl39_work\\auth.json
(outside this repo). The raw secret is NOT committed.

    python derive_auth_token.py        # expects classes4.dex in CWD
"""

import sys, base64, hashlib, json
from loguru import logger; logger.remove()
from androguard.core.dex import DEX
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

# --- extract g,k base64 blobs from ConnextA.<clinit> ---
d=DEX(open('classes4.dex','rb').read())
c=[c for c in d.get_classes() if c.get_name()=='Lcom/digcy/pilot/connext/ConnextA;'][0]
blobs=[]
for m in c.get_methods():
    if m.get_name()=='<clinit>':
        m.load()
        for ins in m.get_code().get_bc().get_instructions():
            if ins.get_name()=='fill-array-data-payload':
                blobs.append(bytes(ins.get_data()))
g_b64, k_b64 = blobs[0], blobs[1]

# --- PKCS#12 PBKDF (RFC 7292 B.2), SHA-1, id=1 (key) ---
def pkcs12_kdf(password, salt, iterations, n, idbyte, hashfn=hashlib.sha1, u=20, v=64):
    # password as BMPString (UTF-16BE + 0x0000 terminator)
    pw = password.encode('utf-16-be') + b'\x00\x00'
    D = bytes([idbyte])*v
    def extend(x):
        if not x: return b''
        L=((len(x)+v-1)//v)*v
        return (x*((L//len(x))+1))[:L]
    S=extend(salt); P=extend(pw); I=bytearray(S+P)
    out=b''
    while len(out)<n:
        A=D+bytes(I)
        for _ in range(iterations): A=hashfn(A).digest()
        out+=A
        if len(out)>=n: break
        B=int.from_bytes((A*((v//len(A))+1))[:v],'big')
        for off in range(0,len(I),v):
            blk=(int.from_bytes(I[off:off+v],'big')+B+1) & ((1<<(v*8))-1)
            I[off:off+v]=blk.to_bytes(v,'big')
    return out[:n]

PASSWORD="com.digcy.pilot"+"123456789"
SALT=bytes([1,2,3,4,5,6])
IV=bytes([0x10,0x4a,0x47,0xb0,0x20,0x65,0xd1,0x48,0x75,0xf2,0x00,0xe3,0x46,0x41,0xf4,0x4a])
key=pkcs12_kdf(PASSWORD,SALT,1024,32,1)
print("derived AES key:", key.hex())

def aes_dec(ct):
    dec=Cipher(algorithms.AES(key),modes.CBC(IV)).decryptor()
    pt=dec.update(ct)+dec.finalize()
    pad=pt[-1]
    if 1<=pad<=16 and pt[-pad:]==bytes([pad])*pad: pt=pt[:-pad]  # PKCS5
    return pt

HDR="com.android.vending.licensing.AESObfuscator-1|"
def unobf_str(b64):
    pt=aes_dec(base64.b64decode(b64)); s=pt.decode('utf-8','replace'); return s[46:]  # strip 46-char header
def unobf_bytes(b64):
    return aes_dec(base64.b64decode(b64))

gstr=unobf_str(g_b64)
print("\nunobfuscate(g) [token source string], len",len(gstr),":")
print(repr(gstr[:120]))
token_hex=gstr.replace(" ","")
try:
    token=bytes.fromhex(token_hex); ok=True
except Exception as e:
    token=b''; ok=False; print("fromHexString FAILED:",e)
print("token bytes (len %d):"%len(token), token.hex() if ok else "N/A")

ebytes=unobf_bytes(k_b64)
print("\nunobfuscateBytes(k) [E buffer] len",len(ebytes),"head:", ebytes[:32].hex())

# write to a Windows-accessible, non-repo location for live_data.py
if ok:
    out={"user_id":1,"token_hex":token.hex(),"e_hex":ebytes.hex()}
    open("/mnt/c/Users/tom/gdl39_work/auth.json","w").write(json.dumps(out))
    print("\n[*] wrote C:\\Users\\tom\\gdl39_work\\auth.json")
