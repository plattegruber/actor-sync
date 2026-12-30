#pragma once

#include "ActorSyncSpace.h"

// Per-link, game-thread only. Credit the send time of the newest acknowledged
// ping, never the arrival time of a delayed reply.
template<typename Id>
class TActorSyncHeartbeat
{
    struct Entry
    {
        Id Ref{};
        double Sent = 0.;
    };
    static constexpr int Capacity = 64;
    Entry Pending[Capacity];
    int Count = 0;
    double LastAck = 0.;

public:
    void Reset(double Connected)
    {
        Count = 0;
        LastAck = Connected;
    }

    bool Safe(double Now, double Lease) const
    {
        return ActorSyncSpace::LeaseSafe(Now,LastAck,Lease);
    }

    bool Track(const Id& Ref, double Sent)
    {
        // Backpressure rather than evicting the oldest in-flight ping.
        if (Count == Capacity || Sent < LastAck) return false;
        Pending[Count++] = Entry{Ref,Sent};
        return true;
    }

    bool Acknowledge(const Id& Ref, double Now, double Lease, double& Rtt)
    {
        if (!Safe(Now,Lease)) return false;
        for (int I=0; I<Count; ++I)
        {
            const auto& Ping = Pending[I];
            if (!(Ping.Ref == Ref)) continue;
            if (Ping.Sent > Now || Ping.Sent < LastAck) return false;
            LastAck = Ping.Sent;
            Rtt = Now - LastAck;
            // The ordered stream and monotonic send clock let us retire
            // earlier refs too. They can no longer advance the lease.
            Count -= I+1;
            for (int J=0; J<Count; ++J) Pending[J] = Pending[J+I+1];
            return true;
        }
        return false;
    }
};
