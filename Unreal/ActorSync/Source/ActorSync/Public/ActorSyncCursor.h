#pragma once

#include <cstdint>

// A snapshot is a transaction. The active revision changes only on commit.
class FActorSyncCursor
{
public:
    enum class EDelta { Apply, Ignore, Refresh };
    using Number = std::int64_t;
    Number Revision() const { return Active; }
    bool Ready() const { return Active >= 0 && !Waiting; }

    bool Begin(Number Revision, Number Count)
    {
        if (Revision < 0 || Revision < Active || Count < 0 || Count > 2147483647) return false;
        Pending = Revision;
        Remaining = Count;
        Waiting = true;
        return true;
    }

    bool Item(bool Duplicate)
    {
        if (!Waiting || Remaining <= 0 || Duplicate) return false;
        --Remaining;
        return true;
    }

    bool Commit(Number Revision)
    {
        if (!Waiting || Pending < 0 || Pending != Revision || Remaining != 0) return false;
        Active = Pending;
        Pending = -1;
        Waiting = false;
        return true;
    }

    EDelta Delta(Number Revision)
    {
        if (!Ready() || Revision <= Active) return EDelta::Ignore;
        if (Revision != Active + 1)
        {
            Waiting = true;
            return EDelta::Refresh;
        }
        Active = Revision;
        return EDelta::Apply;
    }

private:
    Number Active = -1, Pending = -1, Remaining = 0;
    bool Waiting = true;
};
