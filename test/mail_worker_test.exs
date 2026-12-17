defmodule Lyn.MailWorkerTest do
  use ExUnit.Case, async: false

  alias Lyn.{Db, Queue, State}
  alias Lyn.Mail.{Mailer, Message}

  setup do
    State.reset_all()
    on_exit(fn -> Db.reset(); State.reset_all() end)
  end

  test "a worker that has sent no mail itself delivers a queued one" do
    Db.connect("sqlite::memory:")
    Mailer.fake()

    Message.make() |> Message.to("ada@example.com", "Ada") |> Message.subject("Hi") |> Message.text("Hello") |> Mailer.queue()
    # The worker is another process of the operating system: what this one registered isn't there
    State.delete_global(:queue, :handlers)

    assert Queue.work("mail", stop_when_empty: true) == 1
    assert Queue.stats()["pending"] + Queue.stats()["delayed"] + Queue.stats()["failed"] == 0
    assert %{subject: "Hi", text: "Hello"} = Mailer.assert_sent(&(hd(&1.to).name == "Ada"))
  end

  test "the app may still do it in its own way" do
    Db.connect("sqlite::memory:")
    Mailer.fake()
    me = self()
    Queue.register("_lyn_mail_send", fn payload -> send(me, {:mine, payload["subject"]}) end)
    Message.make() |> Message.to("ada@example.com") |> Message.subject("Hi") |> Mailer.queue()
    Queue.work("mail", stop_when_empty: true)
    assert_received {:mine, "Hi"}
  end
end
