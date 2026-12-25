#include "../credential_provider/windows_logon_identity.h"

#include <cassert>

using ligament::ResolveWindowsLogonIdentity;
using ligament::WindowsBypassAccountMatches;
using ligament::WindowsIdentityEqual;
using ligament::WindowsLogonIdentity;

int main() {
    // 1. Domain-joined PC: bare username defaults strictly to joinedDomain,
    //    never local SAM (even if a disabled/active local user shares the name).
    {
        WindowsLogonIdentity id;
        assert(ResolveWindowsLogonIdentity(L"aligorov", L"AALIGOROV", L"NEWUM", true, id));
        assert(id.domain == L"NEWUM");
        assert(id.user == L"aligorov");
        assert(!id.local);
        assert(id.QualifiedName() == L"NEWUM\\aligorov");
    }

    // 2. Workgroup / non-domain PC: bare username resolves to local machine.
    {
        WindowsLogonIdentity id;
        assert(ResolveWindowsLogonIdentity(L"localadmin", L"AALIGOROV", L"", true, id));
        assert(id.domain == L"AALIGOROV");
        assert(id.user == L"localadmin");
        assert(id.local);
        assert(id.QualifiedName() == L"AALIGOROV\\localadmin");
    }

    // 3. Explicit local qualifiers: .\user and MACHINE\user.
    {
        WindowsLogonIdentity id;
        assert(ResolveWindowsLogonIdentity(L".\\aligorov", L"AALIGOROV", L"NEWUM", true, id));
        assert(id.domain == L"AALIGOROV");
        assert(id.user == L"aligorov");
        assert(id.local);

        assert(ResolveWindowsLogonIdentity(L"aaligorov\\aligorov", L"AALIGOROV", L"NEWUM", true, id));
        assert(id.domain == L"aaligorov");
        assert(id.user == L"aligorov");
        assert(id.local);
    }

    // 4. Explicit AD domain qualifier.
    {
        WindowsLogonIdentity id;
        assert(ResolveWindowsLogonIdentity(L"NEWUM\\aligorov", L"AALIGOROV", L"NEWUM", true, id));
        assert(id.domain == L"NEWUM");
        assert(id.user == L"aligorov");
        assert(!id.local);
    }

    // 5. UPN keeps intact user with empty domain (Kerberos / CredUI contract).
    {
        WindowsLogonIdentity id;
        assert(ResolveWindowsLogonIdentity(L"aligorov@newum.pro", L"AALIGOROV", L"NEWUM", true, id));
        assert(id.domain.empty());
        assert(id.user == L"aligorov@newum.pro");
        assert(!id.local);
        assert(id.QualifiedName() == L"aligorov@newum.pro");
    }

    // 6. Fail-closed on unknown join state or empty machine for short / .\ inputs.
    {
        WindowsLogonIdentity id;
        assert(!ResolveWindowsLogonIdentity(L"aligorov", L"AALIGOROV", L"", false, id));
        assert(!ResolveWindowsLogonIdentity(L"aligorov", L"", L"NEWUM", true, id));
        assert(!ResolveWindowsLogonIdentity(L".\\aligorov", L"", L"NEWUM", true, id));
        // Explicit DOMAIN\user and UPN do not require join-state discovery.
        assert(ResolveWindowsLogonIdentity(L"NEWUM\\aligorov", L"", L"", false, id));
        assert(ResolveWindowsLogonIdentity(L"aligorov@newum.pro", L"", L"", false, id));
    }

    // 7. Malformed inputs rejected.
    {
        WindowsLogonIdentity id;
        for (const wchar_t* bad : {L"", L"\\user", L"DOM\\", L"A\\B\\C", L"@dom", L"user@", L"a@b@c"}) {
            assert(!ResolveWindowsLogonIdentity(bad, L"AALIGOROV", L"NEWUM", true, id));
        }
    }

    // 8. BypassAccounts matching enforces local vs domain boundary.
    {
        WindowsLogonIdentity domainShort;
        assert(ResolveWindowsLogonIdentity(L"aligorov", L"AALIGOROV", L"NEWUM", true, domainShort));
        assert(!WindowsBypassAccountMatches(domainShort, L"aligorov"));
        assert(WindowsBypassAccountMatches(domainShort, L"newum\\aligorov"));
        assert(!WindowsBypassAccountMatches(domainShort, L".\\aligorov"));

        WindowsLogonIdentity localExplicit;
        assert(ResolveWindowsLogonIdentity(L".\\aligorov", L"AALIGOROV", L"NEWUM", true, localExplicit));
        assert(WindowsBypassAccountMatches(localExplicit, L"aligorov"));
        assert(WindowsBypassAccountMatches(localExplicit, L".\\aligorov"));
        assert(WindowsBypassAccountMatches(localExplicit, L"aaligorov\\aligorov"));
        assert(!WindowsBypassAccountMatches(localExplicit, L"NEWUM\\aligorov"));

        WindowsLogonIdentity upn;
        assert(ResolveWindowsLogonIdentity(L"aligorov@newum.pro", L"AALIGOROV", L"NEWUM", true, upn));
        assert(!WindowsBypassAccountMatches(upn, L"aligorov"));
        assert(WindowsBypassAccountMatches(upn, L"ALIGOROV@newum.pro"));
    }

    assert(WindowsIdentityEqual(L"NEWUM\\Aligorov", L"newum\\aligorov"));
    assert(!WindowsIdentityEqual(L"NEWUM\\Aligorov", L"NEWUM\\other"));
    return 0;
}
