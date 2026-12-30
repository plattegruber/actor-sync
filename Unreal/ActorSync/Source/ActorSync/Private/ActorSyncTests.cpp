#include "ActorSync.h"
#if WITH_DEV_AUTOMATION_TESTS
#include "ActorSyncSpace.h"
#include "Link.h"
#include "Misc/AutomationTest.h"
#include "Misc/CommandLine.h"
#include "Misc/FileHelper.h"
#include "Misc/Parse.h"

IMPLEMENT_SIMPLE_AUTOMATION_TEST(FActorSyncWireTest, "ActorSync.Protocol.V1",
    EAutomationTestFlags::EditorContext | EAutomationTestFlags::EngineFilter)

bool FActorSyncWireTest::RunTest(const FString& Parameters)
{
    FString Path, Text;
    if (!FParse::Value(FCommandLine::Get(), TEXT("ActorSyncFixture="), Path)
        || !FFileHelper::LoadFileToString(Text,*Path))
    {
        AddError(TEXT("Supply -ActorSyncFixture=/absolute/path/to/fixtures/v1.json"));
        return false;
    }
    auto Fixture=ActorWire::Parse(Text);
    if (!Fixture) return false;
    auto Hello=ActorWire::Parse(ActorWire::Encode(Fixture->GetObjectField(TEXT("hello"))));
    TestEqual(TEXT("protocol"),Hello->GetNumberField(TEXT("v")),1.);
    TestEqual(TEXT("world"),Hello->GetStringField(TEXT("world")),FString(TEXT("demo")));
    auto Frame=Fixture->GetObjectField(TEXT("moving_origin"));
    double Offset=Frame->GetNumberField(TEXT("origin_m"))*100.;
    double P=Frame->GetNumberField(TEXT("world_m"));
    double Local=ActorSyncSpace::Local(P,Offset);
    TestEqual(TEXT("centimeters"),Local,Frame->GetNumberField(TEXT("local_cm")));
    TestEqual(TEXT("inverse"),ActorSyncSpace::World(Local,Offset),P);
    TestEqual(TEXT("velocity"),ActorSyncSpace::Velocity(Frame->GetNumberField(TEXT("world_mps")),
        Frame->GetNumberField(TEXT("origin_mps"))),Frame->GetNumberField(TEXT("local_cmps")));
    auto Q=Frame->GetArrayField(TEXT("rotation"));
    FQuat R(Q[0]->AsNumber(),Q[1]->AsNumber(),Q[2]->AsNumber(),Q[3]->AsNumber());
    TestTrue(TEXT("quarter turn"),R.RotateVector(FVector::ForwardVector).Equals(FVector::RightVector,1.e-6));
    auto Fault=Fixture->GetObjectField(TEXT("partition"));
    TestFalse(TEXT("partition stops simulation"),ActorSyncSpace::LeaseSafe(
        Fault->GetNumberField(TEXT("return"))/1000.,0.,Fault->GetNumberField(TEXT("expires"))/1000.));
    return true;
}
#endif
