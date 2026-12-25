#pragma once

#include <cwctype>
#include <string>

namespace ligament {

struct WindowsLogonIdentity {
    std::wstring domain;
    std::wstring user;
    bool local = false;

    std::wstring QualifiedName() const {
        return domain.empty() ? user : domain + L"\\" + user;
    }
};

inline bool WindowsIdentityEqual(const std::wstring& left, const std::wstring& right) {
    if (left.size() != right.size()) return false;
    for (size_t i = 0; i < left.size(); ++i) {
        if (std::towlower(left[i]) != std::towlower(right[i])) return false;
    }
    return true;
}

// Resolve the target once before MFA. Local SAM contents never choose the
// default identity on a domain-joined computer. This performs no logon probes.
inline bool ResolveWindowsLogonIdentity(const std::wstring& raw,
    const std::wstring& machine, const std::wstring& joinedDomain,
    bool joinStateKnown, WindowsLogonIdentity& result) {
    result = {};
    if (raw.empty()) return false;
    const auto slash = raw.find(L'\\');
    if (slash != std::wstring::npos) {
        if (slash == 0 || slash + 1 == raw.size() ||
            raw.find(L'\\', slash + 1) != std::wstring::npos) return false;
        result.domain = raw.substr(0, slash);
        result.user = raw.substr(slash + 1);
        if (result.domain == L".") {
            if (machine.empty()) return false;
            result.domain = machine;
            result.local = true;
        } else {
            result.local = !machine.empty() && WindowsIdentityEqual(result.domain, machine);
        }
        return true;
    }
    const auto at = raw.find(L'@');
    if (at != std::wstring::npos) {
        if (at == 0 || at + 1 == raw.size() || raw.find(L'@', at + 1) != std::wstring::npos) return false;
        // Kerberos and CredUI accept the UPN intact with an empty domain.
        result.user = raw;
        return true;
    }
    if (!joinStateKnown || machine.empty()) return false;
    result.user = raw;
    result.domain = joinedDomain.empty() ? machine : joinedDomain;
    result.local = joinedDomain.empty();
    return true;
}

// A bare exception is local-only. A domain exception must name the actual
// qualified target, including when that target originated from a short input.
inline bool WindowsBypassAccountMatches(const WindowsLogonIdentity& identity,
    const std::wstring& configured) {
    if (identity.user.empty() || configured.empty()) return false;
    if (configured.find_first_of(L"\\@/") == std::wstring::npos) {
        return identity.local && WindowsIdentityEqual(configured, identity.user);
    }
    if (WindowsIdentityEqual(configured, identity.QualifiedName())) return true;
    return identity.local && WindowsIdentityEqual(configured, L".\\" + identity.user);
}

} // namespace ligament
