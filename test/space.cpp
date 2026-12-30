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
