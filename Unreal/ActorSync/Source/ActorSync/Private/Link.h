#pragma once
#include "Async/Async.h"
#include "Common/TcpSocketBuilder.h"
#include "Serialization/JsonSerializer.h"
#include "SocketSubsystem.h"
#include "Sockets.h"

namespace ActorWire
{
    using Object = TSharedPtr<FJsonObject>;

    inline FString Encode(const Object& Data)
    {
        FString Text;
        auto Writer = TJsonWriterFactory<TCHAR,TCondensedJsonPrintPolicy<TCHAR>>::Create(&Text);
        FJsonSerializer::Serialize(Data.ToSharedRef(), Writer);
        return Text;
    }

    inline Object Parse(const FString& Text)
    {
        Object Data;
        FJsonSerializer::Deserialize(TJsonReaderFactory<>::Create(Text), Data);
        return Data;
    }

    inline Object Message(const FString& Kind)
    {
        auto Data = MakeShared<FJsonObject>();
        Data->SetStringField(TEXT("kind"),Kind);
        Data->SetStringField(TEXT("id"),FGuid::NewGuid().ToString(EGuidFormats::Digits));
        return Data;
    }
}

// Worker owns the socket. Only immutable messages cross the thread boundary.
struct FActorSyncLink
{
    using Object = ActorWire::Object;
    TAtomic<bool> Stop{false}, Done{false};
    TAtomic<int32> Incoming{0}, Outgoing{0};
    TQueue<Object> In, Control;
    FCriticalSection Lock;
    TMap<FString,Object> Latest;
    int32 Coalesced = 0;

    void Queue(Object Data, bool Motion)
    {
        if (Motion)
        {
            FScopeLock Guard(&Lock);
            const FString Group = Data->GetStringField(TEXT("group"));
            if (Latest.Contains(Group)) ++Coalesced;
            if (Latest.Num() >= 256) Stop = true;
            else Latest.Add(Group, Data);
        }
        else
        {
            if (Data->GetStringField(TEXT("kind")) == TEXT("release"))
            {
                FScopeLock Guard(&Lock);
                Latest.Remove(Data->GetStringField(TEXT("group")));
            }
            if (++Outgoing > 256) Stop = true;
            else Control.Enqueue(Data);
        }
    }

    bool Next(Object& Data)
    {
        if (Control.Dequeue(Data)) { --Outgoing; return true; }
        FScopeLock Guard(&Lock);
        auto It = Latest.CreateIterator();
        if (!It) return false;
        Data = It.Value();
        It.RemoveCurrent();
        return true;
    }

    void Run(int32 Port)
    {
        FSocket* Socket = FTcpSocketBuilder(TEXT("ActorSync")).AsBlocking();
        if (Socket)
        {
            auto Address = ISocketSubsystem::Get(PLATFORM_SOCKETSUBSYSTEM)->CreateInternetAddr();
            Address->SetLoopbackAddress();
            Address->SetPort(Port);
            if (Socket->Connect(*Address))
            {
                Socket->SetNoDelay(true);
                Socket->SetNonBlocking(true);
                Pump(Socket);
            }
            Socket->Close();
            ISocketSubsystem::Get(PLATFORM_SOCKETSUBSYSTEM)->DestroySocket(Socket);
        }
        Done = true;
    }

    void Pump(FSocket* Socket)
    {
        TArray<uint8> Line, Bytes;
        int32 Cursor = 0;
        while (!Stop)
        {
            Object Data;
            if (Cursor == Bytes.Num() && Next(Data))
            {
                const FString Text = ActorWire::Encode(Data) + TEXT("\n");
                FTCHARToUTF8 UTF8(*Text);
                if (UTF8.Length()>65536) return;
                Bytes.Reset();
                Bytes.Append(reinterpret_cast<const uint8*>(UTF8.Get()), UTF8.Length());
                Cursor = 0;
            }
            if (Cursor < Bytes.Num() && Socket->Wait(ESocketWaitConditions::WaitForWrite, FTimespan::Zero()))
            {
                int32 Sent = 0;
                if (!Socket->Send(Bytes.GetData()+Cursor,Bytes.Num()-Cursor,Sent)) return;
                Cursor += Sent;
            }
            if (Socket->Wait(ESocketWaitConditions::WaitForRead,FTimespan::FromMilliseconds(1)))
            {
                uint8 Buffer[8192];
                int32 N = 0;
                if (!Socket->Recv(Buffer,sizeof(Buffer),N) || N<=0) return;
                for (int32 I=0; I<N; ++I)
                {
                    if (Buffer[I]!='\n')
                    {
                        if (Line.Num()>=65535) return;
                        Line.Add(Buffer[I]);
                        continue;
                    }
                    Line.Add(0);
                    Object Parsed = ActorWire::Parse(UTF8_TO_TCHAR(reinterpret_cast<const char*>(Line.GetData())));
                    if (!Parsed) return;
                    // Let TCP apply backpressure during large snapshots. Stop is also
                    // set by the game thread if the lease is lost during a stall.
                    while (!Stop && Incoming.Load()>=512) FPlatformProcess::SleepNoStats(.001f);
                    if (Stop) return;
                    ++Incoming;
                    In.Enqueue(Parsed);
                    Line.Reset();
                }
            }
        }
    }
};
