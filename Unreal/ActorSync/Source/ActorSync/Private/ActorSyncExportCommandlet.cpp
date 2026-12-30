#include "ActorSyncExportCommandlet.h"
#include "ActorSyncFields.h"
#include "Engine/BlueprintGeneratedClass.h"
#include "Engine/SCS_Node.h"
#include "Engine/SimpleConstructionScript.h"
#include "Misc/FileHelper.h"
#include "Misc/Parse.h"
#include "Serialization/JsonSerializer.h"
#include "UObject/UnrealType.h"

UActorSyncExportCommandlet::UActorSyncExportCommandlet()
{
    IsClient = IsServer = false;
    IsEditor = true;
    LogToConsole = true;
}

#if WITH_EDITOR
namespace ActorSyncExport
{
    // Native default subobjects and Blueprint SCS templates both exist
    // without spawning the class or running a construction script.
    static UActorSyncComponent* TemplateFor(UClass* Class)
    {
        if (!Class) return nullptr;
        TSet<UActorSyncComponent*> Components;
        TArray<UObject*> Objects;
        Class->GetDefaultObject()->GetDefaultSubobjects(Objects);
        for (auto* Object : Objects)
            if (auto* C = Cast<UActorSyncComponent>(Object)) Components.Add(C);

        auto* Actual = Cast<UBlueprintGeneratedClass>(Class);
        for (auto* BP = Actual; BP; BP = Cast<UBlueprintGeneratedClass>(BP->GetSuperClass()))
        {
            if (!BP->SimpleConstructionScript) continue;
            for (auto* Node : BP->SimpleConstructionScript->GetAllNodes())
                if (Node)
                    if (auto* C = Cast<UActorSyncComponent>(Node->GetActualComponentTemplate(Actual)))
                        Components.Add(C);
        }
        if (Components.Num() != 1) return nullptr;
        return *Components.CreateConstIterator();
    }

    static TArray<TSharedPtr<FJsonValue>> Names(const TArray<FString>& Source)
    {
        TArray<TSharedPtr<FJsonValue>> Result;
        for (const auto& Name : Source) Result.Add(MakeShared<FJsonValueString>(Name));
        return Result;
    }

    static TSharedPtr<FJsonObject> Describe(UClass* Class, const FString& Type)
    {
        auto Data = MakeShared<FJsonObject>();
        const auto* C = TemplateFor(Class);
        if (!C || C->TypeKey != Type) return Data;
        TArray<TSharedPtr<FJsonValue>> Rows;
        for (const auto& B : C->Bindings)
        {
            auto Row = MakeShared<FJsonObject>();
            Row->SetStringField(TEXT("field"), B.Field);
            Row->SetStringField(TEXT("property"), B.Property.ToString());
            Row->SetStringField(TEXT("writer"), ActorSyncFields::WriterName(B.Writer));
            Row->SetStringField(TEXT("type"), ActorSyncFields::PropertyType(FindFProperty<FProperty>(Class, B.Property)));
            Rows.Add(MakeShared<FJsonValueObject>(Row));
        }
        Data->SetArrayField(TEXT("bindings"), Rows);
        Data->SetArrayField(TEXT("commands"), Names(C->Commands));
        Data->SetArrayField(TEXT("events"), Names(C->Events));
        return Data;
    }
}
#endif

int32 UActorSyncExportCommandlet::Main(const FString& Params)
{
#if WITH_EDITOR
    FString Output;
    if (!FParse::Value(*Params, TEXT("Output="), Output) || Output.IsEmpty()) return 1;
    const auto* Settings = GetDefault<UActorSyncSettings>();
    auto Data = MakeShared<FJsonObject>();
    auto Versions = MakeShared<FJsonObject>();
    auto Types = MakeShared<FJsonObject>();
    for (const auto& Pair : Settings->Versions) Versions->SetNumberField(Pair.Key, Pair.Value);
    for (const auto& Pair : Settings->Classes)
        Types->SetObjectField(Pair.Key, ActorSyncExport::Describe(Pair.Value.LoadSynchronous(), Pair.Key));
    Data->SetObjectField(TEXT("versions"), Versions);
    Data->SetObjectField(TEXT("types"), Types);
    FString Text;
    const auto Writer = TJsonWriterFactory<>::Create(&Text);
    if (!FJsonSerializer::Serialize(Data, Writer)) return 1;
    return FFileHelper::SaveStringToFile(Text, *Output, FFileHelper::EEncodingOptions::ForceUTF8WithoutBOM) ? 0 : 1;
#else
    return 1;
#endif
}
