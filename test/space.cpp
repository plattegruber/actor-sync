#include "ActorSyncHeartbeat.h"
#include "ActorSyncCursor.h"
#include "ActorSyncSpace.h"
#include <cassert>
#include <iostream>

int main() {
    double position, offset, expected, speed, drift, localSpeed, expiry, resume;
    if (!(std::cin >> position >> offset >> expected >> speed >> drift >> localSpeed >> expiry >> resume)) return 1;
    const auto local = ActorSyncSpace::Local(position,offset*100);
    assert(local == expected);
    assert(ActorSyncSpace::World(local,offset*100) == position);
    assert(ActorSyncSpace::Velocity(speed,drift) == localSpeed);
    assert(ActorSyncSpace::LeaseSafe(1,0,expiry/1000));
    assert(!ActorSyncSpace::LeaseSafe(resume/1000,0,expiry/1000));

    TActorSyncHeartbeat<int> pings;
    double rtt = -1.;
    pings.Reset(0.);
    assert(pings.Track(1,0.) && pings.Track(2,1.));
    assert(pings.Acknowledge(1,1.12,5.,rtt) && rtt==1.12);
    assert(!pings.Acknowledge(1,1.13,5.,rtt));
    assert(pings.Track(3,2.));
    assert(pings.Acknowledge(2,2.12,5.,rtt) && rtt==1.12);
    for (int i=3; i<=23; ++i) {
        assert(pings.Track(i+1,i));
        assert(pings.Acknowledge(i,i+.12,5.,rtt) && rtt>1.119 && rtt<1.121);
    }
    assert(pings.Safe(25.999,5.) && !pings.Safe(26.,5.));
    assert(!pings.Acknowledge(24,26.,5.,rtt));
    pings.Reset(27.);
    assert(!pings.Acknowledge(24,27.1,5.,rtt));
    assert(pings.Track(25,28.) && pings.Track(26,29.));
    assert(pings.Acknowledge(26,29.1,5.,rtt));
    assert(!pings.Acknowledge(25,29.2,5.,rtt) && pings.Safe(32.9,5.));
    for (int i=0; i<64; ++i) assert(pings.Track(i,30.+.001*i));
    assert(!pings.Track(64,30.1) && pings.Acknowledge(0,30.2,5.,rtt));
    assert(pings.Track(64,30.3));

    using Delta = FActorSyncCursor::EDelta;
    FActorSyncCursor cursor;
    assert(!cursor.Ready() && !cursor.Commit(0));
    assert(cursor.Begin(4,2) && cursor.Item(false));
    assert(!cursor.Item(true) && !cursor.Commit(4));
    assert(!cursor.Ready());
    assert(cursor.Begin(5,1) && cursor.Item(false));
    assert(!cursor.Commit(4));
    assert(cursor.Commit(5) && cursor.Ready());
    assert(cursor.Delta(5)==Delta::Ignore);
    assert(cursor.Delta(6)==Delta::Apply);
    assert(cursor.Delta(8)==Delta::Refresh);
    assert(!cursor.Ready() && cursor.Revision()==6);
    assert(cursor.Delta(7)==Delta::Ignore);
    assert(!cursor.Begin(3,0));
    assert(cursor.Begin(10,1000));
    for(int i=0; i<1000; ++i) assert(cursor.Item(false));
    assert(cursor.Commit(10) && cursor.Ready());
    constexpr std::int64_t maxRevision=9007199254740991LL;
    assert(cursor.Begin(maxRevision-1,0) && cursor.Commit(maxRevision-1));
    assert(cursor.Delta(maxRevision)==Delta::Apply);
}
