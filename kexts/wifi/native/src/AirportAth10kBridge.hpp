// SPDX-License-Identifier: GPL-3.0-or-later
// AirportAth10kBridge.hpp — the native front end's logic, kept free of IOKit
// so it runs in host tests: it maps WCL scan/join requests onto the ath10k
// core's control ABI (src/shared/Ath10kControl.hpp, the same calls the
// menu-bar app made), runs the WPA2 supplicant in the kernel, converts the
// core's BSS cache into WCL scan-result messages and drives the join state
// machine from periodic polls of the core. The kext (AirportAth10kInterface)
// supplies Core (controlRequest) and Sink (postMessage/link state) and a timer.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#ifdef KERNEL
#include <libkern/libkern.h> // snprintf
#else
#include <stdio.h>
#endif
#include "AirportWCL.hpp"
#include "../../src/shared/Ath10kControl.hpp"
#include "../../src/shared/Ath10kSupplicant.hpp"
#if AIRPORT_ATH10K_WPASEC
#include "../../src/shared/Ath10kSAE.hpp"
#endif

namespace AirportBridge {
// IOReturn values (IOKit/IOReturn.h); the kext static_asserts they match.
constexpr int kSuccess=0;
constexpr int kError=int(0xe00002bc),kBadArgument=int(0xe00002c2),kExclusiveAccess=int(0xe00002c5);
constexpr int kUnsupported=int(0xe00002c7),kBusy=int(0xe00002d5),kTimeout=int(0xe00002d6);
constexpr int kOffline=int(0xe00002d7),kNotReady=int(0xe00002d8),kNotAttached=int(0xe00002d9);
constexpr int kAborted=int(0xe00002eb),kNotFound=int(0xe00002f0),kNotPermitted=int(0xe00002e2);

struct Core { virtual int call(const AthControl::Request &,AthControl::Response &)=0; };
struct Sink {
    virtual void post(uint32_t message,const void *data,size_t length)=0; // IO80211Controller::postMessage
    virtual void linkState(bool up)=0;                                       // BSD/IO80211 link
};

inline uint16_t le16(const uint8_t *p){return uint16_t(p[0]|(uint16_t(p[1])<<8));}
inline uint32_t le32(const uint8_t *p){return uint32_t(le16(p))|(uint32_t(le16(p+2))<<16);}
inline void put16(uint8_t *p,uint16_t v){p[0]=uint8_t(v);p[1]=uint8_t(v>>8);}
inline void put64(uint8_t *p,uint64_t v){for(unsigned i=0;i<8;++i)p[i]=uint8_t(v>>(8*i));}
inline bool sameMAC(const uint8_t *a,const uint8_t *b){return memcmp(a,b,6)==0;}

// Channels the core scans (src/kext/Ath10kScanPlan.hpp kWMIScanPlan; a host
// test keeps the two tables equal). DFS = receive-only unless the core's
// Ath10kStationDFS policy allows it (Info bit 256).
struct Channel { uint8_t number; uint16_t mhz; };
static constexpr Channel kChannels[]={
{1,2412},{2,2417},{3,2422},{4,2427},{5,2432},{6,2437},{7,2442},{8,2447},{9,2452},{10,2457},{11,2462},{12,2467},{13,2472},
{36,5180},{40,5200},{44,5220},{48,5240},{52,5260},{56,5280},{60,5300},{64,5320},{100,5500},{104,5520},{108,5540},{112,5560},
{116,5580},{120,5600},{124,5620},{128,5640},{132,5660},{136,5680},{140,5700},{144,5720},{149,5745},{153,5765},{157,5785},{161,5805},{165,5825}};
static constexpr unsigned kChannelCount=sizeof(kChannels)/sizeof(kChannels[0]);
inline bool channelDFS(unsigned c){return c>=52 && c<=144;}
inline bool channelKnown(unsigned c){for(const auto &k:kChannels)if(k.number==c)return true;return false;}

// One BSS as the core reports it (control op BSS, with the extensions after
// the RSN IE: SNR, flags, capabilities, interval, rates, HT/VHT elements).
struct Network {
    uint8_t bssid[6]{},ssid[32]{},ssidLength=0,channel=0;
    bool privacy=false,wpa2=false,hidden=false,htPresent=false,htOpPresent=false,vhtPresent=false,vhtOpPresent=false,powerConstraintPresent=false;
    uint16_t rsnLength=0,capabilities=0,beaconInterval=100;
    uint8_t rsn[257]{},rateCount=0,rates[32]{},ht[26]{},htOp[22]{},vht[12]{},vhtOp[5]{},powerConstraintDb=0;
    uint8_t wpa[34]{},wpaLength=0; // WPA1 vendor element
#if AIRPORT_ATH10K_WPASEC
    uint8_t rsnxe[18]{},rsnxeLength=0; // AP's RSNXE
#endif
    uint32_t snr=0;
    int32_t rssi() const {return int32_t(snr>95?95:snr)-95;} // Linux ath10k convention (Ath10kControl.hpp): signal = SNR + noise floor (-95 dBm)
};
inline bool decodeNetwork(const uint8_t *d,uint32_t length,Network &n){
    if(!d || length<44)return false;
    n=Network{};
    n.ssidLength=d[0];if(n.ssidLength>32)return false;
    n.privacy=d[1]!=0;memcpy(n.bssid,d+2,6);memcpy(n.ssid,d+8,32);n.channel=d[40];n.wpa2=d[41]!=0;
    n.rsnLength=le16(d+42);if(n.rsnLength>257 || 44u+n.rsnLength>length)return false;
    memcpy(n.rsn,d+44,n.rsnLength);
    uint32_t at=44u+n.rsnLength;
    if(length>=at+4){n.snr=le32(d+at);at+=4;}
    if(length>=at+4){n.hidden=(le32(d+at)&2u)!=0;at+=4;}
    if(length>=at+105){
        n.capabilities=le16(d+at);n.beaconInterval=le16(d+at+2);n.rateCount=d[at+4];if(n.rateCount>32)n.rateCount=32;
        memcpy(n.rates,d+at+5,32);const uint8_t present=d[at+37];
        n.htPresent=present&1;n.htOpPresent=present&2;n.vhtPresent=present&4;n.vhtOpPresent=present&8;
        memcpy(n.ht,d+at+38,26);memcpy(n.htOp,d+at+64,22);memcpy(n.vht,d+at+86,12);memcpy(n.vhtOp,d+at+98,5);
        n.powerConstraintPresent=d[at+103]!=0;n.powerConstraintDb=d[at+104];
#if AIRPORT_ATH10K_WPASEC
        if(length>=at+105+19 && d[at+105]<=sizeof(n.rsnxe)){n.rsnxeLength=d[at+105];memcpy(n.rsnxe,d+at+106,n.rsnxeLength);}
#endif
        at+=105+(AIRPORT_ATH10K_WPASEC?19u:0u);
        if(length>=at+1 && d[at]>=6 && d[at]<=sizeof(n.wpa) && length>=at+1u+d[at] && d[at+1]==221 && d[at+2]+2u==d[at]){
            n.wpaLength=d[at];memcpy(n.wpa,d+at+1,n.wpaLength);}
    }
    if(!n.beaconInterval)n.beaconInterval=100;
    return true;
}
inline uint16_t channelSpec(unsigned channel){return uint16_t(channel|(channel>14?0xd000:0x1000));}
// --- Channel width and chanspec --------------------------------------------
// IO80211/WCL decode Broadcom (d11ac) chanspecs: channel 7:0 (the center
// channel for 40/80 MHz), control sideband 10:8, bandwidth 13:11 (20 MHz
// 0x1000, 40 0x1800, 80 0x2000), band 15:14 (2.4 GHz 0, 5 GHz 0xc000).
// Hardware run 7: WCL's candidate list printed "bandWidth 2" (0x1000>>11) for
// an HT40 BSS and the family logged "bw 20" for the HT40 link, because every
// scan result carried a 20 MHz chanspec (as AirportItlwm sends); a VHT80 BSS
// then looks no better to WCL than a 20 MHz one. The scan results now carry
// the width the BSS operates with (HT/VHT operation elements, capped at the
// card's 80 MHz), the associated BSS the width the core negotiated.
struct ChannelWidth { uint8_t primary=0,center=0; uint16_t mhz=20; };
inline bool valid40Center(unsigned center,unsigned primary){
    if(primary<=14)return center>=3 && center<=11 && (center==primary+2 || center+2==primary);
    static constexpr uint8_t centers[]={38,46,54,62,102,110,118,126,134,142,151,159};
    for(uint8_t c:centers)if(c==center)return primary==center-2u || primary==center+2u;
    return false;
}
inline bool valid80Center(unsigned center,unsigned primary){
    static constexpr uint8_t centers[]={42,58,106,122,138,155};
    for(uint8_t c:centers)if(c==center)return primary+6>=center && primary<=center+6u && (primary+6-center)%4==0;
    return false;
}
// The width of a BSS as its HT/VHT operation elements describe it, at most maxMHz.
inline ChannelWidth bssWidth(const Network &n,unsigned maxMHz=80){
    ChannelWidth w;w.primary=w.center=n.channel;w.mhz=20;
    if(maxMHz<40 || !n.htOpPresent || n.htOp[0]!=n.channel)return w;
    const uint8_t offset=n.htOp[1]&3;const bool anyWidth=(n.htOp[1]&4)!=0;
    if(anyWidth && (offset==1 || offset==3)){
        const unsigned center=offset==1?n.channel+2u:unsigned(n.channel)-2u;
        if(valid40Center(center,n.channel)){w.center=uint8_t(center);w.mhz=40;}
    }
    if(maxMHz>=80 && n.channel>14 && n.vhtOpPresent && n.vhtOp[0]>=1 && w.mhz==40){
        // 80, 80+80 and 802.11-2016 160 signalling: CCFS0 is the center of the
        // primary 80 MHz; the deprecated 160 form (width 2) gives the 160 center.
        const unsigned seg0=n.vhtOp[1];
        const unsigned center=n.vhtOp[0]==2?(n.channel<seg0?seg0-8u:seg0+8u):seg0;
        if(valid80Center(center,n.channel)){w.center=uint8_t(center);w.mhz=80;}
    }
    return w;
}
inline uint16_t widthSpec(const ChannelWidth &w){
    const uint16_t band=w.primary>14?0xc000:0;
    if(w.mhz==40)return uint16_t(band|0x1800|(w.primary>w.center?0x0100:0)|w.center);
    if(w.mhz==80)return uint16_t(band|0x2000|(((w.primary+6u-w.center)/4u)<<8)|w.center);
    return uint16_t(band|0x1000|w.primary);
}
// The control (primary) channel of a chanspec WCL hands back (join candidates).
inline unsigned controlChannel(uint16_t spec){
    const unsigned channel=spec&0xff,sideband=(spec>>8)&7;
    switch(spec&0x3800){
    case 0x1800:return (sideband&1)?channel+2:channel-2;
    case 0x2000:return channel-6+4*(sideband&3);
    default:return channel;
    }
}
// Information elements as a beacon would carry them, in the usual order.
inline size_t buildIEs(const Network &n,uint8_t *out,size_t capacity){
    size_t at=0;
    auto put=[&](uint8_t id,const uint8_t *v,size_t len){if(at+2+len>capacity)return false;out[at++]=id;out[at++]=uint8_t(len);memcpy(out+at,v,len);at+=len;return true;};
    uint8_t zeros[32]{};
    if(!put(0,n.hidden?zeros:n.ssid,n.hidden?0:n.ssidLength))return 0;
    const size_t basic=n.rateCount<8?n.rateCount:8;
    if(basic && !put(1,n.rates,basic))return 0;
    const uint8_t ds=n.channel;
    if(!put(3,&ds,1))return 0;
    if(n.powerConstraintPresent && !put(32,&n.powerConstraintDb,1))return 0;
    if(n.rateCount>8 && !put(50,n.rates+8,n.rateCount-8))return 0;
    if(n.htPresent && !put(45,n.ht,26))return 0;
    if(n.htOpPresent && !put(61,n.htOp,22))return 0;
    if(n.rsnLength>=2){if(at+n.rsnLength>capacity)return 0;memcpy(out+at,n.rsn,n.rsnLength);at+=n.rsnLength;}
#if AIRPORT_ATH10K_WPASEC
    if(n.rsnxeLength>=2){if(at+n.rsnxeLength>capacity)return 0;memcpy(out+at,n.rsnxe,n.rsnxeLength);at+=n.rsnxeLength;} // WCL sees the H2E capability
#endif
    if(n.wpaLength>=6){if(at+n.wpaLength>capacity)return 0;memcpy(out+at,n.wpa,n.wpaLength);at+=n.wpaLength;}
    if(n.vhtPresent && !put(191,n.vht,12))return 0;
    if(n.vhtOpPresent && !put(192,n.vhtOp,5))return 0;
    return at;
}
// WCL scan-result message: BeaconMetadata followed by the IEs (WCL.hpp layout).
inline size_t buildScanResult(const Network &n,uint8_t *out,size_t capacity,unsigned maxMHz=80){
    if(capacity<sizeof(AirportWCL::BeaconMetadata)+64)return 0;
    auto *m=reinterpret_cast<AirportWCL::BeaconMetadata *>(out);
    *m=AirportWCL::BeaconMetadata{};
    uint8_t *ies=out+sizeof(*m);
    size_t length=buildIEs(n,ies,capacity-sizeof(*m));
    if(!length)return 0;
#if !AIRPORT_ATH10K_WPASEC
    length=AirportWCL::selectWPA2TransitionMode(ies,length); // gate on: SAE is usable, the transition RSN is shown as it is
#endif
    m->ieLength=uint32_t(length);m->channelSpec=widthSpec(bssWidth(n,maxMHz));m->channel=n.channel;
    m->ssidLength=n.hidden?0:n.ssidLength;if(!n.hidden)memcpy(m->ssid,n.ssid,n.ssidLength);
    memcpy(m->bssid,n.bssid,6);m->rssi=n.rssi();m->noise=-95;m->snr=int16_t(n.snr);
    m->interval=n.beaconInterval;m->capability=n.capabilities;
    m->flags=AirportWCL::SSIDPresent|AirportWCL::RSSIValid;
    return sizeof(*m)+length;
}
// A beacon frame for BEACON_INFO (length + 802.11 beacon). The core keeps no
// raw beacons; WCL polls this to see fresh reception, so the TSF advances.
inline size_t buildBeaconFrame(const Network &n,uint64_t tsfMicroseconds,uint16_t sequence,uint8_t *out,size_t capacity){
    if(capacity<4+36+64)return 0;
    uint8_t *f=out+4;memset(f,0,36);
    f[0]=0x80;memset(f+4,0xff,6);memcpy(f+10,n.bssid,6);memcpy(f+16,n.bssid,6);put16(f+22,uint16_t(sequence<<4));
    put64(f+24,tsfMicroseconds);put16(f+32,n.beaconInterval);put16(f+34,n.capabilities);
    size_t ies=buildIEs(n,f+36,capacity-4-36);
    if(!ies)return 0;
    const uint32_t length=uint32_t(36+ies);memcpy(out,&length,4);
    return 4+length;
}

// Join parameters after validation against what the core supports.
struct JoinPlan {
    bool secure=false,hidden=false,macSet=false;uint8_t bssid[6]{},ssid[32]{},ssidLength=0,pmk[32]{},mac[6]{};
#if AIRPORT_ATH10K_WPASEC
    // Decided by planJoin from the WCL request and the AP's RSN; the station RSN
    // and RSNXE by the join (PMKSA cache). upperAuth/keyCipher/key: the WCL key.
    bool sae=false,enterprise=false,mfpc=false,mfpr=false,h2e=false,extended=false,pmksa=false,havePMKID=false;
    uint8_t akm=AthSecurity::akmPSK,group=0,passwordLength=0,password[AthSAE::kMaxPassword]{},pmkid[16]{};
    uint8_t stationRSN[64]{},stationRSNLength=0,stationRSNXE[3]{},stationRSNXELength=0;
    uint32_t upperAuth=0,keyCipher=0,keyLength=0;uint8_t key[AirportWCL::kJoinKeyMax]{};
#endif
};
#if AIRPORT_ATH10K_WPASEC
// PMF policy (boot-arg airportath10k_pmf): 0 off (SAE and PMF-required networks
// are refused), 1 capable when the AP is, required when it requires it
// (default), 2 required on every PMF-capable AP.
inline const char *planSecurity(const AirportWCL::JoinRequest &j,const Network &n,JoinPlan &p,unsigned pmfMode){
    using namespace AthSecurity;
    RSNInfo rsn;
    if(!n.rsnLength)return n.wpaLength?"wpa1-only-not-supported":"wpa2-psk-ccmp-pairwise-required";
    if(!parseRSN(n.rsn,n.rsnLength,rsn) || (rsn.caps&((1u<<9)|(1u<<13))))return "rsn-not-understood";
    if(!rsn.pairwiseCCMP)return "tkip-pairwise-not-supported";
    p.group=rsn.group;
    if(p.sae){
        if(!rsn.akm(akmSAE))return "sae-not-offered";
        p.akm=akmSAE;p.h2e=rsnxeH2E(n.rsnxe,n.rsnxeLength);
    }else if(p.enterprise){
        const bool sha=(j.upperAuth&((1u<<11)|AirportWCL::kAuthWPA3Enterprise))!=0;
        p.akm=rsn.akm(akm8021XSHA256)&&(sha||!rsn.akm(akm8021X))?akm8021XSHA256:(rsn.akm(akm8021X)?akm8021X:0);
        if(!p.akm)return "enterprise-akm-not-offered";
    }else{
        p.akm=rsn.akm(akmPSKSHA256)&&((j.upperAuth&(1u<<10))||!rsn.akm(akmPSK))?akmPSKSHA256:(rsn.akm(akmPSK)?akmPSK:0);
        if(!p.akm)return (rsn.akm(akmSAE)||rsn.akm(24))?"wpa3-sae-only-not-supported":((rsn.akm(akm8021X)||rsn.akm(akm8021XSHA256))?"enterprise-not-supported":"wpa2-psk-ccmp-pairwise-required");
    }
    const bool wpa3=p.sae || (j.upperAuth&AirportWCL::kAuthWPA3Enterprise);
    if(pmfMode==0 ? (rsn.mfpr || wpa3) : (wpa3 && !rsn.mfpc))return "pmf-required-not-supported";
    p.mfpc=pmfMode>=1 && rsn.mfpc;
    if(p.mfpc && rsn.groupMgmt && rsn.groupMgmt!=cipherBIP){
        if(wpa3 || rsn.mfpr)return "pmf-cipher-not-supported";
        p.mfpc=false; // WPA2 with an unusable group management cipher: no PMF
    }
    p.mfpr=p.mfpc && (rsn.mfpr || pmfMode==2);
    p.extended=p.sae || p.enterprise || p.mfpc || p.akm!=akmPSK;
    return nullptr;
}
#endif
// WCL hands Personal networks the PMK (apple80211 cipher PMK/PMKSA, 32 bytes;
// WCL.hpp classifyLegacyAuth). WPA2-Personal and WPA2/WPA3 transition networks
// (PSK offered) are accepted; SAE-only, enterprise, WEP and PMF-required are not.
#if AIRPORT_ATH10K_WPASEC
inline const char *planJoin(const AirportWCL::JoinRequest &j,const Network *n,JoinPlan &plan,unsigned pmfMode=1){
#else
inline const char *planJoin(const AirportWCL::JoinRequest &j,const Network *n,JoinPlan &plan){
#endif
    plan=JoinPlan{};
    const auto authKind=AirportWCL::classifyLegacyAuth(j);
    switch(authKind){
    case AirportWCL::LegacyAuth::Open:plan.secure=false;break;
    case AirportWCL::LegacyAuth::Personal:plan.secure=true;break;
#if AIRPORT_ATH10K_WPASEC
    case AirportWCL::LegacyAuth::Sae:plan.secure=plan.sae=true;break;
    case AirportWCL::LegacyAuth::Enterprise:plan.secure=plan.enterprise=true;break;
#else
    case AirportWCL::LegacyAuth::Enterprise:return "enterprise-not-supported";
#endif
    case AirportWCL::LegacyAuth::Wep:return "wep-not-supported";
    default:return "auth-not-supported";
    }
#if AIRPORT_ATH10K_WPASEC
    plan.upperAuth=j.upperAuth;plan.keyCipher=j.keyCipher;plan.keyLength=j.keyLength;
    if(j.keyLength<=sizeof(plan.key))memcpy(plan.key,j.key,j.keyLength);
    if(plan.sae){
        if(j.keyCipher==AirportWCL::kCipherPWD && j.keyLength>=1 && j.keyLength<=sizeof(plan.password)){plan.passwordLength=uint8_t(j.keyLength);memcpy(plan.password,j.key,j.keyLength);}
    } else if(plan.secure && j.keyLength==32)memcpy(plan.pmk,j.key,32);
#else
    if(plan.secure)memcpy(plan.pmk,j.key,32);
#endif
    memcpy(plan.bssid,j.bssid,6);
    plan.ssidLength=uint8_t(j.ssidLength);memcpy(plan.ssid,j.ssid,j.ssidLength);
    if(!n)return nullptr; // not in the last scan: the session scans first and re-checks
#if AIRPORT_ATH10K_WPASEC
    if(plan.secure){
        if(const char *why=planSecurity(j,*n,plan,pmfMode))return why;
    }
#else
    if(plan.secure && !n->wpa2){
        // Name the reason (the refusal's 802.11 status follows from it, refusalStatus).
        AthSecurity::RSNInfo rsn;
        if(!n->rsnLength)return n->wpaLength?"wpa1-only-not-supported":"wpa2-psk-ccmp-pairwise-required";
        if(!AthSecurity::parseRSN(n->rsn,n->rsnLength,rsn))return "rsn-not-understood";
        if(!rsn.akm(2) && (rsn.akm(8) || rsn.akm(24)))return "wpa3-sae-only-not-supported";
        if(!rsn.akm(2) && (rsn.akm(1) || rsn.akm(5)))return "enterprise-not-supported";
        if(rsn.mfpr)return "pmf-required-not-supported";
        if(!rsn.pairwiseCCMP)return "tkip-pairwise-not-supported";
        return "wpa2-psk-ccmp-pairwise-required";
    }
#endif
    if(!plan.secure && n->privacy)return "protected-network-not-supported";
    if(!channelKnown(n->channel))return "bss-channel-unsupported";
    plan.hidden=n->hidden;
    if(!n->hidden && (n->ssidLength!=j.ssidLength || memcmp(n->ssid,j.ssid,j.ssidLength)))return "ssid-mismatch";
    return nullptr;
}
// IEEE 802.11 status for a join this card cannot make: reported to WCL in
// AssocComplete/ConnectComplete as the association result, like a real
// refusal, so macOS records an incompatible network instead of a wrong
// password (a synchronous error or an auth-style failure made airportd ask for
// the password again). 0 = not a capability refusal.
inline uint16_t refusalStatus(const char *why){
    if(!why)return 0;
    if(!strcmp(why,"wpa3-sae-only-not-supported") || !strcmp(why,"enterprise-not-supported") || !strcmp(why,"auth-not-supported"))return 43; // invalid AKMP
#if AIRPORT_ATH10K_WPASEC
    if(!strcmp(why,"sae-not-offered") || !strcmp(why,"enterprise-akm-not-offered"))return 43;
    if(!strcmp(why,"pmf-cipher-not-supported"))return 31;
#endif
    if(!strcmp(why,"tkip-pairwise-not-supported") || !strcmp(why,"wpa1-only-not-supported") || !strcmp(why,"wpa2-psk-ccmp-pairwise-required"))return 42; // invalid pairwise cipher
    if(!strcmp(why,"pmf-required-not-supported"))return 31; // robust management frame policy violation
    if(!strcmp(why,"wep-not-supported"))return 13;           // authentication algorithm not supported
    if(!strcmp(why,"protected-network-not-supported") || !strcmp(why,"rsn-not-understood"))return 40; // invalid element
    if(!strcmp(why,"bss-channel-unsupported"))return 24;     // channels not supported
    return 1;
}
inline void buildConnectRequest(const JoinPlan &p,AthControl::Request &r){
    r=AthControl::Request{};r.operation=AthControl::Connect;r.index=p.hidden?1:0;
    r.data[0]=p.ssidLength;r.data[1]=p.secure?1:0;memcpy(r.data+2,p.bssid,6);memcpy(r.data+8,p.ssid,p.ssidLength);
    r.length=8u+p.ssidLength;
#if AIRPORT_ATH10K_WPASEC
    if(p.extended){ // extended Connect (Ath10kControl.hpp): flags, AKM, station MAC, station RSN, RSNXE
        uint8_t *x=r.data+r.length;
        x[0]=uint8_t((p.sae && !p.pmksa?1:0)|(p.mfpc?2:0)|(p.mfpr?4:0)|(p.enterprise?8:0)|(p.macSet?16:0));
        x[1]=p.akm;if(p.macSet)memcpy(x+2,p.mac,6);x[8]=p.stationRSNLength;memcpy(x+9,p.stationRSN,p.stationRSNLength);
        x[9+p.stationRSNLength]=p.stationRSNXELength;memcpy(x+10+p.stationRSNLength,p.stationRSNXE,p.stationRSNXELength);
        r.index|=2;r.length+=10u+p.stationRSNLength+p.stationRSNXELength;
        return;
    }
#endif
    if(p.macSet){ // Private Wi-Fi Address: the extended block with the station MAC alone (flags 16)
        uint8_t *x=r.data+r.length;memset(x,0,10);x[0]=16;memcpy(x+2,p.mac,6);
        r.index|=2;r.length+=10;
    }
}

// --- Scan requests --------------------------------------------------------
// Core scan channels are kChannels indices (the core's kWMIScanPlan order).
inline uint64_t allChannelMask(){return (uint64_t(1)<<kChannelCount)-1;}
inline uint64_t channelBit(unsigned channel){for(unsigned i=0;i<kChannelCount;++i)if(kChannels[i].number==channel)return uint64_t(1)<<i;return 0;}
// The channels a WCL scan request names (its apple80211 bitmap), all of them when it names none.
inline uint64_t scanMaskFromWCL(const AirportWCL::ScanRequest &s){
    if(!s.channelCount)return allChannelMask();
    uint64_t mask=0;
    for(unsigned i=0;i<kChannelCount;++i)if(AirportWCL::scanChannelSelected(s.channels,true,kChannels[i].number))mask|=uint64_t(1)<<i;
    return mask;
}
struct ScanPlan { uint64_t mask=0; uint8_t ssid[32]{}; uint8_t ssidLength=0; bool passive=false; };
// Control ABI Scan, index 0: with the core's scan options (Info capability
// 2048) a 42-byte block: channel mask u64 (0 = all), flags (1 passive only),
// SSID length, SSID; a full undirected scan stays the plain request.
inline void buildScanRequest(const ScanPlan &p,bool options,AthControl::Request &r){
    r=AthControl::Request{};r.operation=AthControl::Scan;r.index=0;
    if(!options)return;
    const uint64_t mask=p.mask==allChannelMask()?0:p.mask;
    if(!mask && !p.ssidLength && !p.passive)return;
    put64(r.data,mask);r.data[8]=p.passive?1:0;r.data[9]=p.ssidLength;memcpy(r.data+10,p.ssid,p.ssidLength);r.length=42;
}

// Snapshot of the core from one Status + Info poll.
#if AIRPORT_ATH10K_WPASEC
// PMKSA cache (WCL setCLEAR_PMKSA_CACHE): the PMK of a completed SAE exchange or
// 802.1X authentication, per BSSID + AKM, so a rejoin can name it by PMKID in
// the association. The AP may ignore it, full authentication then runs.
struct PMKSACache {
    static constexpr unsigned kSlots=8;static constexpr uint64_t kLifetimeMs=12ull*3600*1000; // dot11RSNAConfigPMKLifetime
    struct Entry { bool valid=false;uint8_t bssid[6]{},akm=0,pmk[32]{},pmkid[16]{};uint64_t expiresMs=0,addedMs=0; } entries[kSlots]{};
    const Entry *find(const uint8_t *bssid,uint8_t akm,uint64_t nowMs) const {
        for(const auto &e:entries)if(e.valid && e.akm==akm && !memcmp(e.bssid,bssid,6) && nowMs<e.expiresMs)return &e;
        return nullptr;
    }
    void remove(const uint8_t *bssid,uint8_t akm){for(auto &e:entries)if(e.valid && e.akm==akm && !memcmp(e.bssid,bssid,6)){AthSecurity::wipe(&e,sizeof(e));e=Entry{};}}
    void add(const uint8_t *bssid,uint8_t akm,const uint8_t *pmk,const uint8_t *pmkid,uint64_t nowMs){
        remove(bssid,akm);
        unsigned slot=0;for(unsigned i=0;i<kSlots;++i){if(!entries[i].valid){slot=i;break;}if(entries[i].addedMs<entries[slot].addedMs)slot=i;}
        auto &e=entries[slot];AthSecurity::wipe(&e,sizeof(e));e=Entry{};e.valid=true;memcpy(e.bssid,bssid,6);e.akm=akm;memcpy(e.pmk,pmk,32);memcpy(e.pmkid,pmkid,16);
        e.addedMs=nowMs;e.expiresMs=nowMs+kLifetimeMs;
    }
    void clear(){for(auto &e:entries){AthSecurity::wipe(&e,sizeof(e));e=Entry{};}}
};
#endif
struct CoreStatus {
    bool reachable=false,runtime=false,scanDone=false,link=false,txBusy=false,secure=false,eapolTxFailed=false,disconnecting=false,scanning=false;
    uint32_t stage=0,phase=0,count=0,scanGeneration=0,channel=0,width=0,nss=0,scanBits=0,stateBits=0,psBits=0,beaconMisses=0,txHalfDbm=0,caps=0;
    int32_t rssi=INT32_MIN;uint8_t local[6]{},bssid[6]{};char error[96]{};char country[3]{'0','0',0};bool stationDFS=false;
#if AIRPORT_ATH10K_WPASEC
    uint32_t security=0;uint16_t associationStatus=0; // Info [116], [126..127]
#endif
};

// The session: WCL requests in, core polls, WCL events out. Single-threaded
// (the kext runs every entry point under the IO80211 work-queue gate).
//
// Scans: a WCL request is never refused for being busy. Cached results
// (heard in the last 30 s) are posted at once, so the menu fills before the
// radio has moved; a core scan of the requested channels then runs as soon
// as the core can (a scan the core started itself is adopted, overlapping
// requests are merged), its results are posted as they arrive, and ScanDone
// follows when every requested channel has been covered. While a join or
// leave owns the radio the request is answered from the cache after 1.5 s.
//
// Joins: setWCL_ASSOCIATE starts the core's Connect (vdev, peer, auth, assoc)
// once the core is idle, scanning first (directed, the candidate's channel)
// when the core's BSS cache lacks the BSSID. AssocComplete, LinkStatus and
// FirstBeacon are posted when the core reaches stage 10 (associated, vdev up);
// the in-kernel supplicant runs the 4-way handshake with the PMK from WCL and
// installs the keys; the BSD link and ConnectComplete follow the authorized
// port. Nothing waits on a fixed delay; the kext polls every 20 ms while a
// scan or join is in progress.
template<class Crypto> class Session {
public:
    enum class State : uint8_t { Offline, Ready, Joining, Connected, Leaving, Restarting };
    static constexpr uint64_t kCacheFreshMs=30000,kCacheKeepMs=120000,kScanGraceMs=1500,kScanLimitMs=40000,kJoinLimitMs=30000,kJoinEnterpriseLimitMs=90000;
    Session(Core &core,Sink &sink):core(core),sink(sink){}
    State state() const {return state_;}
    static const char *stateName(State s){
        switch(s){case State::Offline:return "offline";case State::Ready:return "ready";case State::Joining:return "joining";
        case State::Connected:return "connected";case State::Leaving:return "leaving";case State::Restarting:return "restarting";}
        return "?";
    }
    bool scanning() const {return wclScanOwed || coreScan;}
    bool wclScanPending() const {return wclScanOwed;}
    bool coreScanning() const {return coreScan;}
    bool joining() const {return state_==State::Joining;}
    // Fast polling while something waits on the core.
    bool busy() const {return state_==State::Joining || state_==State::Leaving || scanning();}
    bool linkUp() const {return state_==State::Connected && status.link;}
    const CoreStatus &core_() const {return status;}
    // The BSS WCL is associated with: from AssocComplete on (WCL then reads
    // EXTENDED_BSS_INFO, BSS_INFO, RSSI, CHANNEL before the 4-way handshake ends).
    const Network *associated() const {return (state_==State::Connected || (state_==State::Joining && assocNotified))?&joined:nullptr;}
    uint32_t networkCount() const {return count;}
    const Network &network(uint32_t i) const {return networks[i<count?i:0];}
    bool powered() const {return power;}

    // --- WCL requests ----------------------------------------------------
    int startScan(const AirportWCL::ScanRequest &req,uint64_t nowMs){
        if(state_==State::Offline || state_==State::Restarting || !power)return kNotReady;
        const uint64_t mask=scanMaskFromWCL(req);
        if(!mask)return kUnsupported;
        if(wclScanOwed){ // merged into the scan WCL already waits for (the wildcard probe covers different SSIDs)
            wclWant.mask|=mask;
            if(req.type!=2 && (req.ssidLength!=wclWant.ssidLength || memcmp(req.ssid,wclWant.ssid,wclWant.ssidLength)))wclWant.ssidLength=0;
            if(req.type!=2)wclWant.passive=false;
            return kSuccess;
        }
        wclScanOwed=true;wclWant=ScanPlan{};wclWant.mask=mask;wclWant.passive=req.type==2;
        if(req.type!=2 && req.ssidLength && req.ssidLength<=32){wclWant.ssidLength=uint8_t(req.ssidLength);memcpy(wclWant.ssid,req.ssid,req.ssidLength);}
        wclScanRequestedMs=nowMs;wclCachePending=true;
        return kSuccess;
    }
    void abortScan(){
        if(!wclScanOwed)return;
        if(coreScan && !coreScanForJoin)call(AthControl::Scan,1);
        finishWCLScan(kAborted);
    }
    int startJoin(const AirportWCL::JoinRequest &request,uint64_t nowMs){
        if(state_==State::Offline || state_==State::Restarting || !power)return kNotReady;
        if(state_==State::Joining)return kBusy;
        AirportWCL::JoinRequest j=request;
        const unsigned chosen=chooseCandidate(j);
        if(chosen){memcpy(j.bssid,j.candidateBSSID[chosen],6);j.channelSpec=j.candidateSpec[chosen];}
        const Network *n=find(j.bssid);
        if(bandPreference && !chosen && n && n->rssi()<kBandPreferDbm){
            if(const Network *strong=findStronger5GHz(*n,nowMs)){
                memcpy(j.bssid,strong->bssid,6);
                j.channelSpec=widthSpec(bssWidth(*strong,reportWidth?80u:20u));
                if(j.candidateCount){memcpy(j.candidateBSSID[0],j.bssid,6);j.candidateSpec[0]=j.channelSpec;}
                n=strong;
            }
        }
        describeCandidates(j,chosen);
        JoinPlan plan;
#if AIRPORT_ATH10K_WPASEC
        const char *why=planJoin(j,n,plan,pmfMode);
#else
        const char *why=planJoin(j,n,plan);
#endif
        if(why){
            setError(why);AthSecurity::wipe(&plan,sizeof(plan));
            if(!strcmp(why,"ssid-mismatch"))return kBadArgument;
            // A network this card cannot join: accepted, then refused with an
            // 802.11 status on the next poll (refusalStatus), not as a driver error.
            if(state_==State::Connected){if(linkIndicated)postLink(false,3);requestDisconnect();} // a card leaves the old network for a new join
            memcpy(joinBSSID,j.bssid,6);refusal=refusalStatus(why);
            state_=State::Joining;joinStartedMs=nowMs;joinPhase=JoinPhase::Refuse;assocNotified=false;
            return kSuccess;
        }
        // Roaming: WCL has no REASSOC path here (setWCL_REASSOC's layout is opaque),
        // so a move to another BSS of the same SSID arrives as a new ASSOCIATE while
        // connected; it is served as a disconnect + connect with the same PMK.
        if(state_==State::Connected && !sameMAC(joinBSSID,j.bssid) && joined.ssidLength==plan.ssidLength &&
           !memcmp(joined.ssid,plan.ssid,plan.ssidLength)){++roams;roamStartedMs=nowMs;}
        pending=plan;AthSecurity::wipe(&plan,sizeof(plan));
        memcpy(joinBSSID,j.bssid,6);
        joinChannel=uint8_t(controlChannel(j.channelSpec));
        if(!channelKnown(joinChannel))joinChannel=n?n->channel:0;
        state_=State::Joining;joinStartedMs=nowMs;joinPhase=JoinPhase::Prepare;joinRescanned=false;joinCancelMs=joinScanCancelMs=0;
        assocNotified=firstBeaconNotified=false;keysSubmitted=m4Sent=authorized=false;pendingLength=0;clearRekey();
#if AIRPORT_ATH10K_WPASEC
        resetSAE();supplicantActive=false;pmksaFallbackTried=false;
#endif
        return kSuccess;
    }
    int abortJoin(uint64_t nowMs){
        leaveNetwork(nowMs);
        sink.post(AirportWCL::JoinAbortComplete,nullptr,0);
        return kSuccess;
    }
    int leaveNetwork(uint64_t nowMs){
        (void)nowMs;
        if(state_==State::Joining)finishJoin(1,3,kAborted);
        if(state_==State::Connected){
            if(linkIndicated)postLink(false,3);
            requestDisconnect();
            state_=State::Leaving;
        }
        wipeSecurity();
        return kSuccess;
    }
    int setPower(bool on,uint64_t nowMs){
        if(power==on)return kSuccess;
        power=on;
        if(!on){if(wclScanOwed)finishWCLScan(kOffline);if(coreScan)call(AthControl::Scan,1);leaveNetwork(nowMs);}
        return kSuccess;
    }
    int setPowerSave(bool on){powerSave=on;powerSaveSynced=false;return kSuccess;}
    // System sleep/wake (the controller's PM state, not the user's Wi-Fi
    // switch): timestamps and the outcome for the registry mirror.
    void pmSleep(uint64_t nowMs){lastSleepMs=nowMs;waking=false;wakeResult="sleeping";++wakeSerial;}
    void pmWake(uint64_t nowMs){lastWakeMs=nowMs;waking=true;wakeResult="pending";++wakeSerial;}
    // Private Wi-Fi Address from WCL (nullptr = back to the permanent address);
    // applied to the firmware vdev by the next join (extended Connect, flags 16).
    void setStationMAC(const uint8_t *mac){stationMACSet=mac!=nullptr;if(mac)memcpy(stationMAC,mac,6);else memset(stationMAC,0,6);}
    bool hasStationMAC() const {return stationMACSet;}
#if AIRPORT_ATH10K_WPASEC
    // airportath10k_pmf (planSecurity); set by the kext from the boot-arg before the first poll.
    unsigned pmfMode=1;
    void clearPMKSA(){pmksa.clear();}
    // WCL's setCIPHER_KEY (802.1X): the PMK or MSK of the finished EAP exchange.
    // 32 bytes (PMK, or an MSK WCL truncated) or a 64-byte MSK: the PMK is its
    // first 32 bytes (12.7.1.3). The key must name this AP when it names one.
    int setCipherKey(uint32_t cipher,const uint8_t *key,uint32_t length,const uint8_t *ea,uint64_t nowMs){
        if(!key || !(cipher==6 || cipher==7 || cipher==9))return kUnsupported;
        if(length!=32 && !(cipher==9 && length==64))return kBadArgument;
        if(state_==State::Connected && pending.enterprise)return kSuccess; // reauthentication: the keys in use stay valid
        if(state_!=State::Joining || !pending.enterprise || joinPhase!=JoinPhase::Handshake)return kNotReady;
        uint8_t any=0;if(ea)for(unsigned i=0;i<6;++i)any|=ea[i];
        if(any && !sameMAC(ea,joined.bssid))return kBadArgument;
        memcpy(pending.pmk,key,32);
        // Full EAP ran: the PMKSA the association named (if any) is replaced.
        if(pending.pmksa){pending.pmksa=pending.havePMKID=false;}
        if(!beginSupplicant(nowMs))return kError;
        return kSuccess;
    }
    bool stationRSN(const uint8_t *&ie,size_t &n) const {
        if(!pending.secure || !pending.stationRSNLength)return false;
        ie=pending.stationRSN;n=pending.stationRSNLength;return true;
    }
    uint32_t pmksaCount() const {uint32_t c=0;for(const auto &e:pmksa.entries)if(e.valid)++c;return c;}
#endif
    void stop(){if(wclScanOwed)finishWCLScan(kOffline);finishJoin(1,0,kOffline);wipeSecurity();coreScan=false;state_=State::Offline;}

    // --- Periodic poll -----------------------------------------------------
    void poll(uint64_t nowMs){
        pollMs=nowMs;
        const bool was=status.reachable && status.runtime;
        readStatus();
        if(!status.reachable || !status.runtime){
            if(was)goOffline(nowMs);
            // 1: suspended, 8: the core reloads its firmware in place after a
            // wake (it comes back by itself); otherwise ask for the guarded restart.
            if(status.reachable && state_!=State::Restarting && !(status.stateBits&(1|8)))requestRestart(nowMs);
            if(waking && (status.stateBits&2)){wakeResult="dma-quarantine";++wakeSerial;}
            return;
        }
        if(!was){ // the core became ready (first time or after a restart)
            state_=State::Ready;restartRequests=0;coreScan=false;
            uint32_t reset=1;sink.post(AirportWCL::ResetInterface,&reset,sizeof(reset));
            AirportWCL::DriverAvailability a{};a.version=3;a.available=1;a.reason=0xe0821803;
            sink.post(AirportWCL::DriverAvailable,&a,sizeof(a));
            if(status.scanDone)loadNetworks(nowMs,false);
            if(waking){waking=false;wakeMs=uint32_t(nowMs-lastWakeMs);if(strcmp(wakeResult,"restart-requested"))wakeResult="reinit";++wakeSerial;}
        }
        if(status.stateBits&4){requestRestart(nowMs);return;} // wake: restart required
        trackScans(nowMs);
        switch(state_){
        case State::Joining:pollJoin(nowMs);break;
        case State::Connected:pollConnected(nowMs);break;
        case State::Leaving:
            if(!status.disconnecting && status.stage==0)state_=State::Ready;
            else if(status.stage && status.stage!=10 && !status.disconnecting && nowMs>=leaveCancelMs+2000){requestCancel();leaveCancelMs=nowMs;}
            break;
        default:break;
        }
        startScans(nowMs);
    }

    // --- Queries for the get* handlers ---------------------------------------
    bool bssInfo(uint8_t *out,size_t capacity,size_t &length) const {
        if(!associated())return false;
        length=buildScanResult(joined,out,capacity,linkMHz());
        if(length && status.rssi!=INT32_MIN && status.rssi<0 && status.rssi>-120){ // live signal of the associated BSS
            auto *m=reinterpret_cast<AirportWCL::BeaconMetadata *>(out);m->rssi=status.rssi;m->snr=int16_t(status.rssi+95);
        }
        return length!=0;
    }
    bool beaconInfo(uint8_t *out,size_t capacity,uint64_t nowMs){
        if(!associated())return false;
        ++beaconSequence;
        return buildBeaconFrame(joined,(nowMs-joinStartedMs)*1000u,beaconSequence,out,capacity)!=0;
    }
    // Last failure, copied (core texts live in transient responses); errorSerial
    // changes with every update so the registry mirror sees new text.
    const char *lastError="none";uint32_t errorSerial=0;
    uint32_t lastDisconnectReason=0; // 802.11 reason of the last link-down/deauth we reported (255 = driver-initiated)
    uint32_t lastScanMs=0,lastJoinMs=0,scanCount=0; // registry mirror: duration of the last core scan and of the last successful join
    uint32_t cacheEvicted=0,cacheDropped=0; // full scan cache: entries replaced / new BSSes not kept
    uint32_t roams=0,lastRoamMs=0;uint64_t roamStartedMs=0; // same-SSID moves to another BSSID (rejoin) and the last one's duration
    // Last system sleep/wake (uptime ms), wake to driver-available (ms) and how
    // the core came back: reinit (firmware reloaded in place), restart-requested
    // (guarded terminate + rematch), dma-quarantine, pending, sleeping.
    uint64_t lastSleepMs=0,lastWakeMs=0;uint32_t wakeMs=0,wakeSerial=0;const char *wakeResult="none";bool waking=false;
    // Options the kext sets from boot-args before the first poll:
    // airportath10k_bw=0 reports every BSS as 20 MHz (AirportItlwm's chanspec);
    // airportath10k_bandpref=1 joins the strongest 5 GHz candidate of a WCL
    // request with several candidates when it is at least kBandPreferDbm.
    bool reportWidth=true,bandPreference=false;
    static constexpr int32_t kBandPreferDbm=-68;
    // Width WCL is told for the associated BSS: what the core negotiated; 20 MHz
    // (valid on every band and channel) while the core reports none (0) or an odd value.
    unsigned linkMHz() const {return reportWidth && (status.width==40 || status.width==80)?status.width:20u;}
    // The last WCL join's candidates: "N: ch44 -55 80MHz*, ch2 -26 40MHz" (* = joined;
    // RSSI and width from our cache, "?" = not in it). No addresses.
    const char *candidateText() const {return candidateLine;}
    uint32_t candidateSerial=0;
    uint32_t lqmQuality() const { // 100/50/20 like AirportItlwm, -2 when down
        if(!linkUp() || status.rssi==INT32_MIN)return uint32_t(-2);
        return status.rssi>=-70?100:(status.rssi>=-85?50:20);
    }
private:
    enum class JoinPhase : uint8_t { Refuse, Prepare, ScanFirst, WaitScan, Connect, Associate, Handshake };
    uint16_t refusal=0;
    Core &core;Sink &sink;
    State state_=State::Offline;
    CoreStatus status{};
    // Scan cache: every BSS heard, with the time it was last heard.
    static constexpr uint32_t kCacheSlots=64;
    Network networks[kCacheSlots]{};uint64_t seenMs[kCacheSlots]{};uint32_t count=0;
    char candidateLine[160]{'n','o','n','e',0};
    Network joined{};JoinPlan pending{};uint8_t joinBSSID[6]{},joinChannel=0;
    // WCL scan owed (ScanDone not posted yet) and the core scan in progress.
    bool wclScanOwed=false,wclCachePending=false;ScanPlan wclWant{};uint64_t wclScanRequestedMs=0;
    bool coreScan=false,coreScanForJoin=false;uint64_t coreScanMask=0,coreScanStartedMs=0;uint32_t coreScanGeneration=0,coreScanPublished=0;
    JoinPhase joinPhase=JoinPhase::Prepare;uint64_t pollMs=0,joinStartedMs=0,joinCancelMs=0,joinScanCancelMs=0,leaveCancelMs=0;bool joinRescanned=false;
    bool assocNotified=false,firstBeaconNotified=false,linkIndicated=false,dataLink=false;
    bool keysSubmitted=false,m4Sent=false,authorized=false;
    AthSecurity::Supplicant<Crypto> supplicant;
    // 56 bytes (TK, GTK, cipher, index, RSC) in the release build; 81 adds the IGTK block when AIRPORT_ATH10K_WPASEC is on.
    static constexpr uint32_t kKeyPayloadBytes=AIRPORT_ATH10K_WPASEC?81:56;
    uint8_t pendingFrame[160]{};size_t pendingLength=0;
    uint8_t rekeyKeys[AthSecurity::Supplicant<Crypto>::keyPayloadLength]{};uint32_t rekeyOperation=0;bool rekeyKeysReady=false,rekeyResponsePending=false;
    uint16_t beaconSequence=0;uint64_t lqmReportedMs=0,restartRequestedMs=0;uint32_t restartRequests=0;
    bool power=true,powerSave=true,powerSaveSynced=false;
    uint8_t stationMAC[6]{};bool stationMACSet=false;
    const Network *find(const uint8_t *bssid) const {for(uint32_t i=0;i<count;++i)if(sameMAC(networks[i].bssid,bssid))return &networks[i];return nullptr;}
    int call(uint32_t op,AthControl::Response &o,const AthControl::Request *req=nullptr){
        AthControl::Request r{};if(req)r=*req;r.operation=op;
        o=AthControl::Response{};return core.call(r,o);
    }
    int call(uint32_t op,uint32_t index=0,const uint8_t *data=nullptr,uint32_t length=0){
        AthControl::Request r{};r.operation=op;r.index=index;r.length=length;if(length)memcpy(r.data,data,length);
        AthControl::Response o{};return core.call(r,o);
    }
    char errorText[96]{};
    void setError(const char *text){
        size_t n=0;if(text)for(;n<sizeof(errorText)-1 && text[n];++n)errorText[n]=text[n];
        errorText[n]=0;lastError=n?errorText:"unknown";++errorSerial;
    }
    void readStatus(){
        AthControl::Response s{},i{};
        const int rs=call(AthControl::Status,s);
        status.reachable=rs==kSuccess;
        if(!status.reachable){status.runtime=false;return;}
        status.runtime=(s.flags&1)!=0;status.scanDone=(s.flags&2)!=0;status.link=(s.flags&4)!=0;status.txBusy=(s.flags&8)!=0;
        status.secure=(s.flags&16)!=0;status.eapolTxFailed=(s.flags&32)!=0;status.disconnecting=(s.flags&64)!=0;status.scanning=(s.flags&256)!=0;
        status.stage=s.stage;status.phase=s.phase;status.count=s.count;memcpy(status.local,s.local,6);memcpy(status.bssid,s.bssid,6);
        memcpy(status.error,s.error,sizeof(status.error));status.error[95]=0;
        if(call(AthControl::Info,i)==kSuccess && i.length>=112){
            const uint32_t caps=le32(i.data);status.caps=caps;status.stationDFS=(caps&256)!=0;
            status.scanGeneration=le32(i.data+4);status.channel=le32(i.data+8);status.rssi=int32_t(le32(i.data+12));
            status.width=le32(i.data+16);status.nss=le32(i.data+20);status.stateBits=le32(i.data+28);
            status.psBits=le32(i.data+84);status.beaconMisses=le32(i.data+88);status.txHalfDbm=le32(i.data+92);status.scanBits=le32(i.data+108);
            if(i.length>=116 && i.data[112]){status.country[0]=char(i.data[112]);status.country[1]=char(i.data[113]);status.country[2]=0;}
#if AIRPORT_ATH10K_WPASEC
            if(i.length>=128){status.security=le32(i.data+116);status.associationStatus=le16(i.data+126);}
#endif
        }
    }
    void goOffline(uint64_t){
        if(wclScanOwed)finishWCLScan(kOffline);
        coreScan=false;finishJoin(1,0,kOffline);
        if(linkIndicated)postLink(false,255);
        setDataLink(false);
        wipeSecurity();state_=State::Offline;
        AirportWCL::DriverAvailability a{};a.version=3;a.available=0;a.reason=0xe0821804;
        sink.post(AirportWCL::DriverAvailable,&a,sizeof(a));
    }
    void requestRestart(uint64_t nowMs){
        if(status.stateBits&2){setError("dma-quarantine");return;} // never restart a quarantined adapter
        if(restartRequests>=3 || nowMs<restartRequestedMs+1000)return;
        if(state_!=State::Restarting){
            if(linkIndicated)postLink(false,255);
            setDataLink(false);
            if(wclScanOwed)finishWCLScan(kOffline);
            coreScan=false;finishJoin(1,0,kOffline);wipeSecurity();
            uint32_t reset=0;sink.post(AirportWCL::ResetInterface,&reset,sizeof(reset));
            state_=State::Restarting;
        }
        restartRequestedMs=nowMs;++restartRequests;
        if(waking){wakeResult="restart-requested";++wakeSerial;}
        call(AthControl::Restart); // on success the core terminates and rematches; this front end goes with it
    }
    void requestDisconnect(){if(call(AthControl::Disconnect)!=kSuccess)call(AthControl::Cancel);}
    void requestCancel(){call(AthControl::Cancel);}

    // --- Join candidates -------------------------------------------------------
    // Which of WCL's candidates to join: the first (WCL's choice) unless band
    // preference is on, in which case:
    //  - a 2.4 GHz first choice upgrades to the strongest 5 GHz candidate >= -68 dBm
    //  - a 5 GHz first choice upgrades to another 5 GHz candidate >= 12 dB stronger
    //    (e.g. a closer mesh node on the same SSID).
    unsigned chooseCandidate(const AirportWCL::JoinRequest &j) const {
        if(!bandPreference || j.candidateCount<2)return 0;
        const Network *first=find(j.candidateBSSID[0]);
        if(!first)return 0;
        const bool firstIs5=(first->channel>14);
        const int32_t threshold=firstIs5?(first->rssi()+12):kBandPreferDbm;
        unsigned best=0;int32_t bestRSSI=INT32_MIN;
        for(unsigned i=1;i<j.candidateCount && i<10;++i){
            const Network *n=find(j.candidateBSSID[i]);
            if(!n || n->channel<=14 || n->rssi()<threshold)continue;
            if(n->ssidLength!=j.ssidLength || memcmp(n->ssid,j.ssid,j.ssidLength))continue;
            if(n->rssi()>bestRSSI){best=i;bestRSSI=n->rssi();}
        }
        return best;
    }
    const Network *findStronger5GHz(const Network &weak,uint64_t nowMs) const {
        const Network *best=nullptr;
        const int32_t minRSSI=(weak.rssi()+15>kBandPreferDbm)?(weak.rssi()+15):kBandPreferDbm;
        for(uint32_t i=0;i<count;++i){
            if(nowMs>seenMs[i]+kCacheKeepMs)continue;
            const Network &c=networks[i];
            if(sameMAC(c.bssid,weak.bssid) || c.channel<=14)continue;
            if(c.ssidLength!=weak.ssidLength || memcmp(c.ssid,weak.ssid,weak.ssidLength))continue;
            if(c.privacy!=weak.privacy || c.wpa2!=weak.wpa2)continue;
            if(c.rssi()<minRSSI)continue;
            if(!best || c.rssi()>best->rssi())best=&c;
        }
        return best;
    }
    void describeCandidates(const AirportWCL::JoinRequest &j,unsigned chosen){
        size_t at=size_t(snprintf(candidateLine,sizeof(candidateLine),"%u:",unsigned(j.candidateCount)));
        for(unsigned i=0;i<j.candidateCount && i<10 && at<sizeof(candidateLine);++i){
            const Network *n=find(j.candidateBSSID[i]);
            const int w=n?snprintf(candidateLine+at,sizeof(candidateLine)-at,"%s ch%u %d %uMHz%s",i?",":"",unsigned(n->channel),int(n->rssi()),unsigned(bssWidth(*n).mhz),i==chosen?"*":"")
                         :snprintf(candidateLine+at,sizeof(candidateLine)-at,"%s ch%u ?%s",i?",":"",controlChannel(j.candidateSpec[i]),i==chosen?"*":"");
            if(w<0)break;
            at+=size_t(w);
        }
        ++candidateSerial;
    }

    // --- Scan cache ----------------------------------------------------------
    bool readNetwork(uint32_t index,Network &n){
        AthControl::Request q{};q.index=index;AthControl::Response r{};
        return call(AthControl::BSS,r,&q)==kSuccess && decodeNetwork(r.data,r.length,n);
    }
    // Full cache: a new BSS replaces the stalest entry if that one is no longer
    // fresh, else the weakest if the new one is stronger, else it is dropped.
    // Before, the stalest entry always went: in a dense 2.4 GHz neighbourhood the
    // 5 GHz BSSes (swept last, refreshed by fewer scans) were the ones evicted.
    void merge(const Network &n,uint64_t nowMs){
        uint32_t slot=count;
        for(uint32_t i=0;i<count;++i)if(sameMAC(networks[i].bssid,n.bssid)){slot=i;break;}
        if(slot==count){
            if(count<kCacheSlots)++count;
            else {
                uint32_t stale=0,weak=0;
                for(uint32_t i=1;i<count;++i){if(seenMs[i]<seenMs[stale])stale=i;if(networks[i].snr<networks[weak].snr)weak=i;}
                if(nowMs>seenMs[stale]+kCacheFreshMs)slot=stale;
                else if(n.snr>networks[weak].snr)slot=weak;
                else {++cacheDropped;return;}
                ++cacheEvicted;
            }
        }
        networks[slot]=n;seenMs[slot]=nowMs;
    }
    void pruneCache(uint64_t nowMs){
        for(uint32_t i=0;i<count;)
            if(nowMs>seenMs[i]+kCacheKeepMs){networks[i]=networks[count-1];seenMs[i]=seenMs[count-1];--count;}
            else ++i;
    }
    void publish(const Network &n){
        uint8_t buffer[sizeof(AirportWCL::BeaconMetadata)+600];
        const size_t length=buildScanResult(n,buffer,sizeof(buffer),reportWidth?80:20);
        if(length)sink.post(AirportWCL::ScanResult,buffer,length);
    }
    bool wanted(const Network &n) const {return wclScanOwed && (channelBit(n.channel)&wclWant.mask)!=0;}
    void publishCached(uint64_t nowMs){
        for(uint32_t i=0;i<count;++i)if(nowMs<=seenMs[i]+kCacheFreshMs && wanted(networks[i]))publish(networks[i]);
    }
    // All entries of the core's BSS cache (the last core scan) into ours.
    void loadNetworks(uint64_t nowMs,bool post){
        for(uint32_t i=0;i<status.count && i<kCacheSlots;++i){Network n;if(readNetwork(i,n)){merge(n,nowMs);if(post && wanted(n))publish(n);}}
        pruneCache(nowMs);
    }

    // --- Scans -----------------------------------------------------------------
    bool startCoreScan(const ScanPlan &plan,uint64_t nowMs,bool forJoin){
        const bool options=(status.caps&2048)!=0;
        AthControl::Request r;buildScanRequest(plan,options,r);AthControl::Response o{};
        const uint32_t expected=status.scanGeneration+1;
        if(core.call(r,o)!=kSuccess)return false; // busy (connection/key/radio work): the next poll retries
        coreScan=true;coreScanForJoin=forJoin;coreScanMask=options?plan.mask:allChannelMask();
        coreScanGeneration=expected;coreScanStartedMs=nowMs;coreScanPublished=0;++scanCount;
        return true;
    }
    void pollCoreScan(uint64_t nowMs){
        const bool done=status.scanGeneration>=coreScanGeneration && status.scanDone;
        if(!done){
            // Results as they arrive: the core fills its cache entry by entry.
            if(status.scanGeneration==coreScanGeneration && status.count>coreScanPublished){
                for(uint32_t i=coreScanPublished;i<status.count && i<kCacheSlots;++i){Network n;if(readNetwork(i,n)){merge(n,nowMs);if(wanted(n))publish(n);}}
                coreScanPublished=status.count;
            }
            if(wclScanOwed && nowMs>coreScanStartedMs+kScanLimitMs)finishWCLScan(kTimeout);
            return;
        }
        coreScan=false;lastScanMs=uint32_t(nowMs-coreScanStartedMs);
        loadNetworks(nowMs,true); // final values (an entry is updated by every frame heard)
        coreScanForJoin=false;
        if(wclScanOwed){
            const bool failed=(status.scanBits&2)!=0;
            wclWant.mask&=~coreScanMask;
            if(failed || !wclWant.mask)finishWCLScan(failed?kTimeout:kSuccess);
        }
    }
    void trackScans(uint64_t nowMs){
        if(wclScanOwed && wclCachePending){wclCachePending=false;publishCached(nowMs);}
        if(coreScan)pollCoreScan(nowMs);
    }
    void startScans(uint64_t nowMs){
        if(!wclScanOwed || coreScan)return;
        const bool radioBusy=state_==State::Joining || state_==State::Leaving || status.disconnecting;
        if(!radioBusy && status.scanning){ // a scan the core started itself (the boot scan): it serves this request
            coreScan=true;coreScanForJoin=false;coreScanMask=allChannelMask();coreScanGeneration=status.scanGeneration;
            coreScanStartedMs=nowMs;coreScanPublished=0;return;
        }
        if(!radioBusy && startCoreScan(wclWant,nowMs,false))return;
        if(nowMs>=wclScanRequestedMs+kScanGraceMs)finishWCLScan(kSuccess); // answered from the cache
    }
    void finishWCLScan(int result){
        if(!wclScanOwed)return;
        wclScanOwed=wclCachePending=false;
        sink.post(AirportWCL::ScanDone,&result,sizeof(result));
    }

    // --- Link and join events -------------------------------------------------
    // WCL LinkStatus event; the BSD link follows the core's data path (the
    // authorized port), so DHCP never starts before the 4-way handshake.
    void postLink(bool up,uint32_t reason){
        if(!up)lastDisconnectReason=reason;
        AirportWCL::LinkStatusEvent e{};memcpy(e.bssid,joinBSSID,6);e.up=up?1:0;e.reason=reason;
        linkIndicated=up;
        sink.post(AirportWCL::LinkStatus,&e,sizeof(e));
        setDataLink(up && status.link);
    }
    void setDataLink(bool up){if(up!=dataLink){dataLink=up;sink.linkState(up);}}
    void finishJoin(uint16_t st,uint16_t reason,int driverStatus){
        if(state_!=State::Joining)return;
        AirportWCL::ConnectionEvent e{};e.status=st;e.reason=reason;memcpy(e.peers[0].bssid,joinBSSID,6);e.peers[0].driverStatus=driverStatus;
        sink.post(AirportWCL::ConnectComplete,&e,sizeof(e));
        if(st){
            if(linkIndicated)postLink(false,reason?reason:1);
            setDataLink(false);
            wipeSecurity();
            // Tear down whatever the core holds for this join; the next join or
            // scan waits for it (state Leaving).
            const bool held=(status.stage && joinPhase>=JoinPhase::Associate) || status.disconnecting;
            if(status.stage && joinPhase>=JoinPhase::Associate)requestDisconnect();
            state_=held?State::Leaving:State::Ready;leaveCancelMs=pollMs;
        } else state_=State::Connected;
    }
    void postDeauth(uint16_t reason){
        lastDisconnectReason=reason;
        AirportWCL::DeauthEvent e{};e.reason=reason;memcpy(e.bssid,joinBSSID,6);
        sink.post(AirportWCL::Deauth,&e,sizeof(e));
    }
    void wipeSecurity(){supplicant.reset();AthSecurity::wipe(pendingFrame,sizeof(pendingFrame));pendingLength=0;clearRekey();AthSecurity::wipe(&pending,sizeof(pending));
#if AIRPORT_ATH10K_WPASEC
        resetSAE();supplicantActive=false;
#endif
    }
    void clearRekey(){AthSecurity::wipe(rekeyKeys,sizeof(rekeyKeys));rekeyOperation=0;rekeyKeysReady=rekeyResponsePending=false;}
    void pollJoin(uint64_t nowMs){
#if AIRPORT_ATH10K_WPASEC
        const uint64_t limit=pending.enterprise?kJoinEnterpriseLimitMs:kJoinLimitMs; // EAP can wait on the user
#else
        const uint64_t limit=kJoinLimitMs;
#endif
        if(nowMs>joinStartedMs+limit){setError("join-timeout");finishJoin(1,1004,kTimeout);return;}
        switch(joinPhase){
        case JoinPhase::Refuse:refuse(refusal);return;
        case JoinPhase::Prepare:
            // The core must be idle: no connection, no teardown, no scan.
            if(status.disconnecting)return;
            if(status.stage){
                if(nowMs>=joinCancelMs+2000){joinCancelMs=nowMs;if(status.stage==10)requestDisconnect();else requestCancel();}
                return;
            }
            if(coreScan || status.scanning){
                if(!coreScanForJoin && nowMs>=joinScanCancelMs+2000){joinScanCancelMs=nowMs;call(AthControl::Scan,1);}
                return;
            }
            joinPhase=find(joinBSSID)?JoinPhase::Connect:JoinPhase::ScanFirst;
            if(joinPhase==JoinPhase::Connect)connect();
            return;
        case JoinPhase::ScanFirst:{
            if(coreScan || status.scanning)return;
            // Directed scan: the candidate's channel (all channels when unknown), the SSID probed by name.
            ScanPlan p{};p.mask=channelBit(joinChannel);if(!p.mask)p.mask=allChannelMask();
            p.ssidLength=pending.ssidLength;memcpy(p.ssid,pending.ssid,pending.ssidLength);
            if(startCoreScan(p,nowMs,true))joinPhase=JoinPhase::WaitScan;
            return;}
        case JoinPhase::WaitScan:
            if(coreScan)return;
            joinPhase=JoinPhase::Connect;connect();
            return;
        case JoinPhase::Connect:connect();return;
        case JoinPhase::Associate:
        case JoinPhase::Handshake:
#if AIRPORT_ATH10K_WPASEC
            if((status.stage==11 || (status.stage==0 && !status.disconnecting)) && pmksaFallback()){if(status.stage==11)requestCancel();return;}
#endif
            if(status.stage==0 && !status.disconnecting){setError(status.error);finishJoin(1,1,kError);return;}
            if(status.stage==11){setError(status.error);requestCancel();finishJoin(1,1,kError);return;}
#if AIRPORT_ATH10K_WPASEC
            if(pending.sae && !pending.pmksa && status.stage==4){serviceSAE(nowMs);return;}
#endif
            if(status.stage!=10)return;
            if(!assocNotified){
                // Associated (vdev up, peer associated): WCL's join manager
                // continues with setCurrentBSS (EXTENDED_BSS_INFO, BSS_INFO).
                assocNotified=true;
                AirportWCL::AssociationEvent a{};memcpy(a.bssid,joinBSSID,6);a.driverStatus=kSuccess;
                sink.post(AirportWCL::AssocComplete,&a,sizeof(a));
                postLink(true,255);
                AirportWCL::FirstBeaconEvent f{};memcpy(f.peer.bssid,joinBSSID,6);
                sink.post(AirportWCL::FirstBeacon,&f,sizeof(f));firstBeaconNotified=true;
                joinPhase=JoinPhase::Handshake;
            }
            if(pending.secure){if(!serviceSupplicant())return;}
#if AIRPORT_ATH10K_WPASEC
            // 802.1X brings the data link up at association for EAP (the core's
            // networkLink); the join completes when the port opens (phase 5).
            if(status.link && (!pending.enterprise || status.phase>=5)){
                if(pending.enterprise)cacheEnterprisePMKSA(nowMs);
#else
            if(status.link){
#endif
                setDataLink(true);
                lastJoinMs=uint32_t(nowMs-joinStartedMs);
                if(roamStartedMs){lastRoamMs=lastJoinMs;roamStartedMs=0;}
                finishJoin(0,0,kSuccess);lqmReportedMs=nowMs;powerSaveSynced=false;
                if(state_==State::Connected)syncPowerSave();
            }
            return;
        }
    }
    // The association result WCL gets for a network the card cannot join.
    void refuse(uint16_t code){
        AirportWCL::AssociationEvent a{};a.status=code?code:1;memcpy(a.bssid,joinBSSID,6);a.driverStatus=kUnsupported;
        sink.post(AirportWCL::AssocComplete,&a,sizeof(a));
        finishJoin(1,a.status,kUnsupported);
        if(status.stage || status.disconnecting){state_=State::Leaving;leaveCancelMs=pollMs;}
    }
    void connect(){
        const Network *n=find(joinBSSID);
        if(!n){
            if(!joinRescanned){joinRescanned=true;joinPhase=JoinPhase::ScanFirst;return;}
            setError("bss-not-in-scan-cache");finishJoin(1,1,kNotFound);return;
        }
        AirportWCL::JoinRequest j{};memcpy(j.ssid,pending.ssid,32);j.ssidLength=pending.ssidLength;memcpy(j.bssid,joinBSSID,6);
        JoinPlan plan=pending;
#if AIRPORT_ATH10K_WPASEC
        memcpy(j.key,plan.key,sizeof(j.key));j.keyLength=plan.keyLength;j.keyCipher=plan.keyCipher;j.lowerAuth=1;j.upperAuth=plan.upperAuth;
        const char *why=planJoin(j,n,plan,pmfMode);AthSecurity::wipe(&j,sizeof(j));
#else
        memcpy(j.key,plan.pmk,32);j.keyLength=plan.secure?32:0;j.keyCipher=6;j.lowerAuth=1;j.upperAuth=plan.secure?(1u<<3):0;
        const char *why=planJoin(j,n,plan);AthSecurity::wipe(&j,sizeof(j));
#endif
        if(why){setError(why);AthSecurity::wipe(&plan,sizeof(plan));refuse(refusalStatus(why));return;}
        if(stationMACSet && memcmp(stationMAC,status.local,6)){plan.macSet=true;memcpy(plan.mac,stationMAC,6);}
#if AIRPORT_ATH10K_WPASEC
        if(!prepareSecureConnect(plan,*n,pollMs)){setError("station-rsn-build-failed");AthSecurity::wipe(&plan,sizeof(plan));refuse(1);return;}
#endif
        uint8_t station[6];memcpy(station,plan.macSet?plan.mac:status.local,6);
#if AIRPORT_ATH10K_WPASEC
        memcpy(stationAddr,station,6); // the supplicant's address when it begins later (SAE, 802.1X)
#endif
        AthControl::Request r;buildConnectRequest(plan,r);AthControl::Response o{};
#if AIRPORT_ATH10K_WPASEC
        // Connect may be retried from pending; everything the request carried is there.
        memcpy(pending.stationRSN,plan.stationRSN,sizeof(plan.stationRSN));pending.stationRSNLength=plan.stationRSNLength;
        memcpy(pending.stationRSNXE,plan.stationRSNXE,sizeof(plan.stationRSNXE));pending.stationRSNXELength=plan.stationRSNXELength;
        pending.extended=plan.extended;pending.mfpc=plan.mfpc;pending.mfpr=plan.mfpr;pending.akm=plan.akm;pending.pmksa=plan.pmksa;
        pending.havePMKID=plan.havePMKID;memcpy(pending.pmkid,plan.pmkid,16);pending.h2e=plan.h2e;pending.group=plan.group;
        if(plan.pmksa)memcpy(pending.pmk,plan.pmk,32);
#endif
        AthSecurity::wipe(&plan,sizeof(plan));
        const int rc=core.call(r,o);
        if(rc==kNotReady || rc==kBusy){joinPhase=JoinPhase::Connect;return;}            // scan still completing: next poll
        if(rc==kExclusiveAccess){joinPhase=JoinPhase::Prepare;return;}                  // the core still holds a connection
        if(rc==kUnsupported && !strcmp(o.error,"configured-bss-not-found") && !joinRescanned){
            joinRescanned=true;joinPhase=JoinPhase::ScanFirst;return;}                   // the core's last scan missed it
        if(rc!=kSuccess){setError(o.error[0]?o.error:"connect-rejected");finishJoin(1,1,rc);return;}
#if AIRPORT_ATH10K_WPASEC
        joined=*n;saePhase=SAEPhase::Begin;supplicantActive=false;
        // The PMK is known now for PSK, a cached PMKSA, or a PMK WCL put in the
        // join; SAE and full 802.1X begin the handshake when theirs exists.
        if(pending.secure && ((!pending.sae && !pending.enterprise) || pending.pmksa || (pending.enterprise && pending.keyLength==32)) && !beginSupplicant(pollMs)){
            setError("supplicant-begin-failed");requestCancel();joinPhase=JoinPhase::Associate;finishJoin(1,1,kError);return;}
        joinPhase=JoinPhase::Associate;
        return;
#else
        if(pending.secure){
            uint8_t nonce[32]{};
            if(!Crypto::random(nonce,32) || !supplicant.begin(pending.pmk,nonce,station,n->bssid,n->rsn,n->rsnLength)){
                AthSecurity::wipe(nonce,32);setError("supplicant-begin-failed");requestCancel();joinPhase=JoinPhase::Associate;finishJoin(1,1,kError);return;}
            AthSecurity::wipe(nonce,32);
        }
        joined=*n;joinPhase=JoinPhase::Associate;
#endif
    }
#if AIRPORT_ATH10K_WPASEC
    // Chooses the station RSN/RSNXE and whether a cached PMKSA is offered.
    bool prepareSecureConnect(JoinPlan &plan,const Network &n,uint64_t nowMs){
        plan.pmksa=false;plan.havePMKID=false;plan.stationRSNLength=plan.stationRSNXELength=0;
        if(!plan.secure || !plan.extended)return true;
        const PMKSACache::Entry *e=nullptr;
        if((plan.sae||plan.enterprise) && !pmksaFallbackTried)e=pmksa.find(joinBSSID,plan.akm,nowMs);
        if(e){plan.pmksa=true;plan.havePMKID=true;memcpy(plan.pmk,e->pmk,32);memcpy(plan.pmkid,e->pmkid,16);}
        const size_t rsn=AthSecurity::buildStationRSN(plan.stationRSN,sizeof(plan.stationRSN),plan.group,plan.akm,plan.mfpc,plan.mfpr,e?e->pmkid:nullptr);
        if(!rsn)return false;
        plan.stationRSNLength=uint8_t(rsn);
        if(plan.sae && !plan.pmksa && !plan.passwordLength)return false; // no password and nothing cached
        if(plan.sae && plan.h2e){plan.stationRSNXE[0]=244;plan.stationRSNXE[1]=1;plan.stationRSNXE[2]=0x20;plan.stationRSNXELength=3;}
        (void)n;
        return true;
    }
    // Starts the 4-way handshake with the PMK now in pending.pmk.
    bool beginSupplicant(uint64_t nowMs){
        (void)nowMs;
        uint8_t nonce[32]{};
        const Network &n=joined;
        bool ok;
        if(!pending.extended)ok=Crypto::random(nonce,32) && supplicant.begin(pending.pmk,nonce,stationAddr,n.bssid,n.rsn,n.rsnLength);
        else ok=Crypto::random(nonce,32) && supplicant.begin(pending.pmk,nonce,stationAddr,n.bssid,n.rsn,n.rsnLength,pending.akm,pending.stationRSN,pending.stationRSNLength,pending.mfpc,
            n.rsnxeLength?n.rsnxe:nullptr,n.rsnxeLength,pending.stationRSNXELength?pending.stationRSNXE:nullptr,pending.stationRSNXELength,pending.havePMKID?pending.pmkid:nullptr);
        AthSecurity::wipe(nonce,32);
        supplicantActive=ok;
        return ok;
    }
    void computePMKID(uint8_t *out) const {
        const char label[]="PMK Name";uint8_t data[8+12];memcpy(data,label,8);memcpy(data+8,joinBSSID,6);memcpy(data+14,stationAddr,6);
        uint8_t digest[32]{};
        if(AthSecurity::akmSHA256(pending.akm)){AthSHA256::HMAC h(pending.pmk,32);h.update(data,sizeof(data));h.final(digest);}
        else Crypto::hmac(pending.pmk,32,data,sizeof(data),digest);
        memcpy(out,digest,16);AthSecurity::wipe(digest,sizeof(digest));
    }
    void cacheEnterprisePMKSA(uint64_t nowMs){
        if(pending.pmksa)return; // the entry in use stays
        uint8_t id[16];computePMKID(id);pmksa.add(joinBSSID,pending.akm,pending.pmk,id,nowMs);AthSecurity::wipe(id,sizeof(id));
    }
    bool pmksaFallback(){
        if(!pending.pmksa || assocNotified)return false;
        // The AP refused the PMKSA (status 53) or the association failed: drop it, run full authentication once.
        pmksa.remove(joinBSSID,pending.akm);
        pending.pmksa=pending.havePMKID=false;
        if(pending.sae && !pending.passwordLength)return false;
        pmksaFallbackTried=true;joinPhase=JoinPhase::Prepare;joinCancelMs=joinScanCancelMs=0;
        supplicant.reset();supplicantActive=false;pendingLength=0;
        return true;
    }
    // --- SAE (Commit/Confirm through SendAuth/ReceiveAuth; Ath10kSAE.hpp) -----
    enum class SAEPhase : uint8_t { Begin, WaitCommit, WaitConfirm, Done, Failed };
    static constexpr uint64_t kSAERetryMs=500;static constexpr unsigned kSAEMaxSends=6;
    void resetSAE(){sae.reset();AthSecurity::wipe(saeFrame,sizeof(saeFrame));saeFrameLength=0;saePhase=SAEPhase::Begin;saeSends=0;saeSendMs=0;saeFramePending=false;}
    // Authentication frame body: algorithm 3 (SAE), transaction, status, payload.
    bool buildSAEFrame(uint16_t transaction,uint16_t statusCode,size_t payload){
        put16(saeFrame,3);put16(saeFrame+2,transaction);put16(saeFrame+4,statusCode);
        saeFrameLength=6+payload;saeFramePending=true;saeSends=0;return saeFrameLength<=sizeof(saeFrame);
    }
    void sendSAEFrame(uint64_t nowMs){
        if(!saeFrameLength)return;
        const int rc=call(AthControl::SendAuth,0,saeFrame,uint32_t(saeFrameLength));
        if(rc==kSuccess){saeFramePending=false;++saeSends;saeSendMs=nowMs?nowMs:1;}
        else if(rc!=kBusy && rc!=kNotReady){setError("sae-send-failed");saeFail(saeFailureReason);}
    }
    bool sendCommit(uint64_t nowMs){
        const size_t n=sae.buildCommit(saeFrame+6,sizeof(saeFrame)-6);
        if(!n || !buildSAEFrame(1,sae.authStatus(),n)){setError(sae.error);saeFail(saeFailureReason);return false;}
        saePhase=SAEPhase::WaitCommit;sendSAEFrame(nowMs);return saePhase!=SAEPhase::Failed;
    }
    bool sendConfirm(uint64_t nowMs){
        const size_t n=sae.buildConfirm(saeFrame+6,sizeof(saeFrame)-6);
        if(!n || !buildSAEFrame(2,0,n)){setError(sae.error);saeFail(saeFailureReason);return false;}
        saePhase=SAEPhase::WaitConfirm;sendSAEFrame(nowMs);return saePhase!=SAEPhase::Failed;
    }
    void saeFail(uint16_t reason){
        saePhase=SAEPhase::Failed;sae.reset();call(AthControl::AuthResult,0);
        joinPhase=JoinPhase::Associate;finishJoin(1,reason,kError);
    }
    void saeComplete(uint64_t nowMs){
        memcpy(pending.pmk,sae.pmk,32);pending.havePMKID=true;memcpy(pending.pmkid,sae.pmkid,16);
        pmksa.add(joinBSSID,pending.akm,pending.pmk,pending.pmkid,nowMs);
        AthSecurity::wipe(pending.password,sizeof(pending.password));pending.passwordLength=0;
        AthSecurity::wipe(pending.key,sizeof(pending.key));pending.keyLength=0; // the password's other copy: the PMK replaces it
        saePhase=SAEPhase::Done;sae.reset();
        call(AthControl::AuthResult,1);
        if(!beginSupplicant(nowMs)){setError("supplicant-begin-failed");requestCancel();finishJoin(1,1,kError);}
    }
    void saeReceive(const uint8_t *frame,uint32_t length,uint64_t nowMs){
        if(length<6)return;
        const uint16_t algorithm=le16(frame),sequence=le16(frame+2),statusCode=le16(frame+4);
        if(algorithm!=3)return;
        const uint8_t *body=frame+6;const uint32_t bodyLength=length-6;
        if(sequence==1 && saePhase==SAEPhase::WaitCommit){
            if(statusCode==AthSAE::kStatusAntiCloggingTokenRequired){
                if(!sae.receiveCommit(body,bodyLength,statusCode)){setError(sae.error);saeFail(saeFailureReason);return;}
                sendCommit(nowMs);return;
            }
            if(!sae.receiveCommit(body,bodyLength,statusCode)){setError(sae.error);saeFail(saeFailureReason);return;}
            sendConfirm(nowMs);
        }else if(sequence==2 && saePhase==SAEPhase::WaitConfirm){
            if(statusCode || !sae.receiveConfirm(body,bodyLength)){setError(statusCode?"sae-confirm-rejected":sae.error);saeFail(saeFailureReason);return;}
            saeComplete(nowMs);
        }
    }
    void serviceSAE(uint64_t nowMs){
        if(saePhase==SAEPhase::Done || saePhase==SAEPhase::Failed)return;
        if(saePhase==SAEPhase::Begin){
            if(!pending.passwordLength || !sae.begin(status.local,joinBSSID,pending.password,pending.passwordLength,nullptr,0,pending.ssid,pending.ssidLength,pending.h2e)){
                setError(sae.error);saeFail(saeFailureReason);return;}
            sendCommit(nowMs);return;
        }
        for(unsigned i=0;i<4 && saePhase!=SAEPhase::Done && saePhase!=SAEPhase::Failed;++i){
            AthControl::Response rx{};
            if(call(AthControl::ReceiveAuth,rx)!=kSuccess)break;
            saeReceive(rx.data,rx.length,nowMs);
            AthSecurity::wipe(rx.data,sizeof(rx.data));
        }
        if(saePhase==SAEPhase::Done || saePhase==SAEPhase::Failed)return;
        if(saeFramePending || (saeSendMs && nowMs>=saeSendMs+kSAERetryMs)){
            if(saeSends>=kSAEMaxSends){setError("sae-no-response");saeFail(saeFailureReason);return;}
            sendSAEFrame(nowMs);
        }
    }
    AthSAE::Session<Crypto::random> sae{};
    SAEPhase saePhase=SAEPhase::Begin;
    uint8_t saeFrame[512]{};size_t saeFrameLength=0;bool saeFramePending=false;unsigned saeSends=0;uint64_t saeSendMs=0;
    static constexpr uint16_t saeFailureReason=23; // 802.1X auth failed: macOS asks for the password again
    PMKSACache pmksa{};
    bool supplicantActive=false,pmksaFallbackTried=false;
    uint8_t stationAddr[6]{};
#endif
    // Returns false when the join has been failed.
    bool serviceSupplicant(){
        using S=AthSecurity::Supplicant<Crypto>;
#if AIRPORT_ATH10K_WPASEC
        if(!supplicantActive)return true; // no PMK yet: the core keeps EAPOL-Key frames queued
#endif
        for(unsigned i=0;i<4 && !rekeyKeysReady && !rekeyResponsePending;++i){
            AthControl::Response rx{};
            if(call(AthControl::ReceiveEAPOL,rx)!=kSuccess)break;
            const auto result=supplicant.receive(rx.data,rx.length);
            AthSecurity::wipe(rx.data,sizeof(rx.data));
            if(result==S::Fatal){setError(supplicant.error);
#if AIRPORT_ATH10K_WPASEC
                if(pending.pmksa){pmksa.remove(joinBSSID,pending.akm);pending.pmksa=pending.havePMKID=false;}
#endif
                fail(23);return false;}
            if(result==S::Keys){
                AthControl::Request keys{};keys.length=kKeyPayloadBytes;memcpy(keys.data,supplicant.keys,keys.length);
                AthControl::Response o{};keys.operation=AthControl::InstallKeys;
                const int r=core.call(keys,o);
                AthSecurity::wipe(keys.data,sizeof(keys.data));AthSecurity::wipe(supplicant.keys,sizeof(supplicant.keys));
                if(r){setError("install-keys-rejected");fail(19);return false;}
                keysSubmitted=true;
            }
            if(result==S::GroupKeys || result==S::PairKeys){
                memcpy(rekeyKeys,supplicant.keys,sizeof(rekeyKeys));
                rekeyOperation=result==S::GroupKeys?AthControl::RekeyGroup:AthControl::RekeyPair;
                rekeyKeysReady=rekeyResponsePending=true;AthSecurity::wipe(supplicant.keys,sizeof(supplicant.keys));
            }
            if(result==S::Keys || result==S::Reply || result==S::GroupKeys || result==S::PairKeys){
                memcpy(pendingFrame,supplicant.output,supplicant.outputLength);pendingLength=supplicant.outputLength;
            }
            if(rekeyKeysReady)break;
        }
        if(rekeyKeysReady){
            const int r=call(rekeyOperation,0,rekeyKeys,kKeyPayloadBytes);
            if(!r){AthSecurity::wipe(rekeyKeys,sizeof(rekeyKeys));rekeyOperation=0;rekeyKeysReady=false;}
            else if(r!=kBusy && r!=kNotReady){setError("rekey-rejected");fail(18);return false;}
        }
        const bool maySend=rekeyResponsePending?status.phase>=5:(!keysSubmitted || status.phase>=3);
        if(pendingLength && !rekeyKeysReady && maySend){
            const int r=call(AthControl::SendEAPOL,0,pendingFrame,uint32_t(pendingLength));
            if(!r){pendingLength=0;if(rekeyResponsePending)rekeyResponsePending=false;else if(keysSubmitted)m4Sent=true;}
            else if(r!=kBusy && r!=kNotReady){setError("eapol-send-failed");fail(15);return false;}
        }
        if(m4Sent && !authorized && !status.txBusy && status.phase==3){
            if(call(AthControl::Authorize)==kSuccess)authorized=true;
        }
        return true;
    }
    void fail(uint16_t reason){
        if(state_==State::Joining)finishJoin(1,reason,kError);
        else if(state_==State::Connected){postLink(false,reason);postDeauth(reason);requestDisconnect();wipeSecurity();state_=State::Leaving;leaveCancelMs=pollMs;}
    }
    void syncPowerSave(){
        const bool have=(status.psBits&1)!=0;
        if(have!=powerSave){if(call(AthControl::RadioOptions,powerSave?1:0)==kSuccess)powerSaveSynced=true;}
        else powerSaveSynced=true;
    }
    void pollConnected(uint64_t nowMs){
        if(status.stage!=10 || status.disconnecting || !status.link){
            // The core dropped the link (AP deauth, beacon loss, cancel).
            const uint16_t reason=status.stage==10 && status.disconnecting?3:(status.beaconMisses?4:1);
            postLink(false,reason);postDeauth(reason);wipeSecurity();
            state_=(status.stage==0 && !status.disconnecting)?State::Ready:State::Leaving;leaveCancelMs=nowMs;
            return;
        }
        if(status.secure && !serviceSupplicant())return;
        if(!powerSaveSynced)syncPowerSave();
        if(nowMs>=lqmReportedMs+2000){
            const uint32_t expected=uint32_t((nowMs-lqmReportedMs)*1000u/(uint32_t(joined.beaconInterval)*1024u));
            lqmReportedMs=nowMs;
            AirportWCL::LqmBeaconUpdate u;
            if(AirportWCL::makeBeaconUpdate(expected?expected:1,u))sink.post(AirportWCL::LqmUpdate,&u,sizeof(u));
        }
    }
};
}
