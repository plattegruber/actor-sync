#include "ActorSync.h"
#if WITH_DEV_AUTOMATION_TESTS
#include "ActorSyncSpace.h"
#include "ActorSyncFields.h"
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
    // Resolve against a reflected test class without spawning an Actor in
    // the editor world. The live install uses the same validation function.
    auto* C = NewObject<UActorSyncComponent>();
    C->TypeKey = TEXT("example");
    const FName Target = GET_MEMBER_NAME_CHECKED(UActorSyncComponent, PersistentId);
    C->Bindings.Emplace(TEXT("label"),Target,EActorSyncWriter::Elixir);
    auto Contracts = ActorWire::Parse(TEXT(R"({"example":{"label":{"writer":"elixir","type":"string"}}})"));
    auto Values = ActorWire::Parse(TEXT(R"({"label":"initial"})"));
    FString Error;
    TArray<FProperty*> Resolved;
    auto Valid = [&]() {
        Error.Reset();
        return ActorSyncFields::Resolve(*C,C->GetClass(),Contracts,Values,false,Resolved,Error);
    };
    TestTrue(TEXT("explicit matching binding"),Valid());
    C->Bindings[0].Writer = EActorSyncWriter::Unset;
    TestFalse(TEXT("missing authority"),Valid());
    TestTrue(TEXT("diagnostic includes type and field"),Error.Contains(TEXT("example.label")));
    C->Bindings[0].Writer = EActorSyncWriter::UnrealWhileGranted;
    TestFalse(TEXT("conflicting authority"),Valid());
    TestTrue(TEXT("diagnostic names local property and both writers"),
        Error.Contains(TEXT("PersistentId expected writer elixir, actual writer unreal_while_granted")));
    C->Bindings[0].Writer = EActorSyncWriter::Elixir;
    C->Bindings[0].Property = GET_MEMBER_NAME_CHECKED(UActorSyncComponent, Bound);
    TestFalse(TEXT("property type mismatch"),Valid());
    C->Bindings[0].Property = NAME_None;
    TestFalse(TEXT("missing property"),Valid());
    C->Bindings[0].Property = Target;
    C->Bindings.Emplace(TEXT("label"),Target,EActorSyncWriter::Elixir);
    TestFalse(TEXT("duplicate destination"),Valid());
    C->Bindings.Reset();
    TestFalse(TEXT("missing binding"),Valid());
    return true;
}
#endif
