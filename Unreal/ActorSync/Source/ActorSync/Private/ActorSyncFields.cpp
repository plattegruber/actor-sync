#include "ActorSyncFields.h"
#include "UObject/UnrealType.h"

namespace ActorSyncFields
{
    Json Child(const Json& Parent, const FString& Name)
    {
        const Json* Value = nullptr;
        return Parent && Parent->TryGetObjectField(Name,Value) && Value ? *Value : Json{};
    }

    static bool Compatible(FProperty* P, const FString& Type)
    {
        if (!P || P->ArrayDim != 1) return false;
        if (Type == TEXT("boolean")) return P->IsA<FBoolProperty>();
        if (Type == TEXT("double")) return P->IsA<FDoubleProperty>();
        if (Type == TEXT("integer")) return P->IsA<FInt64Property>();
        if (Type == TEXT("string") || Type == TEXT("entity_id")) return P->IsA<FStrProperty>();
        return false;
    }

    static bool ValidValue(const Json& Values, const FString& Key, const FString& Type)
    {
        if (!Values) return false;
        if (Type == TEXT("boolean")) return Values->HasTypedField<EJson::Boolean>(Key);
        if (Type == TEXT("string") || Type == TEXT("entity_id"))
            return Values->HasTypedField<EJson::String>(Key);
        if (!Values->HasTypedField<EJson::Number>(Key)) return false;
        const double V = Values->GetNumberField(Key);
        if (!FMath::IsFinite(V) || FMath::Abs(V)>9007199254740991.) return false;
        return Type != TEXT("integer") || (V >= 0 && V == FMath::FloorToDouble(V));
    }

    bool Install(UActorSyncComponent& C, const Json& Contracts, const Json& Values,
                 bool Grant, FString& Error)
    {
        const auto Schema = Child(Contracts,C.TypeKey);
        // Preserve existing vessel components while applications migrate.
        if (C.Bindings.IsEmpty() && C.TypeKey == TEXT("vessel") && !Schema) return true;
        auto Fail = [&](const FString& Field,const FString& Reason)
        {
            Error = C.TypeKey + TEXT(".") + Field + TEXT(" (") + C.PersistentId + TEXT("): ") + Reason;
            return false;
        };
        if (!Schema || !IsValid(C.GetOwner())) return Fail(TEXT("*"),TEXT("missing schema or owner"));
        TSet<FString> Keys;
        TSet<FName> Targets;
        TArray<FProperty*> Resolved;
        // Validate the entire declaration before changing the first property.
        for (const auto& B : C.Bindings)
        {
            if (Keys.Contains(B.Field) || Targets.Contains(B.Property))
                return Fail(B.Field,TEXT("duplicate field or property ")+B.Property.ToString());
            const auto Rule = Child(Schema,B.Field);
            if (!Rule) return Fail(B.Field,TEXT("unknown field"));
            const bool Delegated = B.Writer == EActorSyncWriter::UnrealWhileGranted;
            const FString Expected = Delegated ? TEXT("unreal_while_granted") : TEXT("elixir");
            if (B.Writer == EActorSyncWriter::Unset || Rule->GetStringField(TEXT("writer")) != Expected)
                return Fail(B.Field,TEXT("missing or incompatible authority"));
            // Only local declarations select a property. Never intern a wire name.
            FProperty* P = FindFProperty<FProperty>(C.GetOwner()->GetClass(),B.Property);
            const FString Type = Rule->GetStringField(TEXT("type"));
            if (!Compatible(P,Type)) return Fail(B.Field,TEXT("missing or incompatible property ")+B.Property.ToString());
            if ((!Grant || Delegated) && !ValidValue(Values,B.Field,Type))
                return Fail(B.Field,TEXT("missing or incompatible value"));
            Keys.Add(B.Field);
            Targets.Add(B.Property);
            Resolved.Add(P);
        }
        for (const auto& Pair : Schema->Values)
        {
            const FString Key(*Pair.Key);
            if (Keys.Contains(Key)) continue;
            if (C.TypeKey == TEXT("vessel") && C.Bindings.IsEmpty() &&
                (Key==TEXT("callsign") || Key==TEXT("mission")) &&
                Pair.Value->AsObject()->GetStringField(TEXT("writer"))==TEXT("elixir")) continue;
            return Fail(Key,TEXT("missing property binding"));
        }
        for (int32 I=0; I<C.Bindings.Num(); ++I)
        {
            const auto& B = C.Bindings[I];
            const bool Delegated = B.Writer == EActorSyncWriter::UnrealWhileGranted;
            if (Grant ? !Delegated : (Delegated && C.PhysicsOwner)) continue;
            auto* P = Resolved[I];
            if (auto* Bool = CastField<FBoolProperty>(P))
                Bool->SetPropertyValue_InContainer(C.GetOwner(),Values->GetBoolField(B.Field));
            else if (auto* Number = CastField<FDoubleProperty>(P))
                Number->SetPropertyValue_InContainer(C.GetOwner(),Values->GetNumberField(B.Field));
            else if (auto* Integer = CastField<FInt64Property>(P))
                Integer->SetPropertyValue_InContainer(C.GetOwner(),static_cast<int64>(Values->GetNumberField(B.Field)));
            else if (auto* String = CastField<FStrProperty>(P))
                String->SetPropertyValue_InContainer(C.GetOwner(),Values->GetStringField(B.Field));
        }
        return true;
    }

    bool Capture(UActorSyncComponent& C, FJsonObject& Group)
    {
        if (!C.PhysicsOwner || !IsValid(C.GetOwner())) return false;
        Json Values;
        for (const auto& B : C.Bindings)
        {
            if (B.Writer != EActorSyncWriter::UnrealWhileGranted) continue;
            if (!Values) Values = MakeShared<FJsonObject>();
            FProperty* P = FindFProperty<FProperty>(C.GetOwner()->GetClass(),B.Property);
            if (auto* Bool = CastField<FBoolProperty>(P))
                Values->SetBoolField(B.Field,Bool->GetPropertyValue_InContainer(C.GetOwner()));
            else if (auto* Number = CastField<FDoubleProperty>(P))
            {
                const double V = Number->GetPropertyValue_InContainer(C.GetOwner());
                if (!FMath::IsFinite(V) || FMath::Abs(V)>9007199254740991.) return false;
                Values->SetNumberField(B.Field,V);
            }
            else if (auto* Integer = CastField<FInt64Property>(P))
            {
                const int64 V = Integer->GetPropertyValue_InContainer(C.GetOwner());
                if (V<0 || V>9007199254740991LL) return false;
                Values->SetNumberField(B.Field,static_cast<double>(V));
            }
            else if (auto* String = CastField<FStrProperty>(P))
                Values->SetStringField(B.Field,String->GetPropertyValue_InContainer(C.GetOwner()));
            else return false;
        }
        if (Values) Group.SetObjectField(C.PersistentId,Values);
        return true;
    }
}
