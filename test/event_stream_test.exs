defmodule Norn.EventStreamTest do
  use ExUnit.Case, async: true
  alias Norn.Client

  setup do
    {:ok, id} = Norn.session(model: TestModel)
    [{session, _}] = Registry.lookup(Norn.Registry, {:session, id})
    on_exit(fn -> Norn.close(id) end)
    %{id: id, session: session}
  end

  test "enumeration is lazy, repeatable and independent of a caller's existing attachment", c do
    id = c.id
    stream = Client.events(:local, id)
    assert map_size(:sys.get_state(c.session).observers) == 0
    {:ok, _} = Norn.attach(id)
    assert {:ok, "previous"} = Norn.prompt(id, "previous")
    assert [{:snapshot, %{id: ^id, history: []}}] = Enum.take(stream, 1)

    assert [{:snapshot, %{history: [_, _]}}] =
             Enum.take(Client.events(:local, id, history: :recent), 1)

    assert [me] = Map.keys(:sys.get_state(c.session).observers)
    assert me == self()
    assert_received {:norn, ^id, _, {:finished, {:ok, "previous"}}}
    assert {:ok, _} = Norn.submit(id, "wait")
    assert [{:snapshot, %{active: %{prompt: "wait"}}}] = Enum.take(stream, 1)
    assert Norn.info(id).active != nil
    assert :ok = Norn.cancel(id)
    assert_receive {:norn, ^id, _, {:finished, {:error, :cancelled}}}
  end

  test "a reader stops with an explicit error if its event queue fills", c do
    stream = Client.events(:local, c.id)

    events =
      stream
      |> Stream.map(fn item ->
        if match?({:snapshot, _}, item) do
          for n <- 1..550, do: :ok = Norn.rename(c.id, "work #{n}")
        end

        item
      end)
      |> Enum.to_list()

    assert List.last(events) == {:error, :consumer_lag}
    assert :sys.get_state(c.session).observers == %{}
    assert Norn.info(c.id).name == "work 550"
    assert {:ok, "continues"} = Norn.prompt(c.id, "continues")
  end

  test "a crash, a normal close and a missing session have distinct outcomes", c do
    session = c.session

    assert [{:snapshot, _}, {:error, :interrupted}] =
             Client.events(:local, c.id)
             |> Enum.map(fn
               {:snapshot, _} = item ->
                 Process.exit(session, :kill)
                 item

               other ->
                 other
             end)

    assert [{:error, :not_found}] = Enum.to_list(Client.events(:local, c.id))

    {:ok, id} = Norn.session(model: TestModel)

    assert [{:snapshot, _}, {:event, nil, {:renamed, "closed"}}, :closed] =
             Client.events(:local, id)
             |> Enum.map(fn
               {:snapshot, _} = item ->
                 :ok = Norn.rename(id, "closed")
                 :ok = Norn.close(id)
                 item

               other ->
                 other
             end)
  end

  test "a caller crash and a raised reducer both release the supervised observer", c do
    owner = self()

    reader =
      spawn(fn ->
        Client.events(:local, c.id)
        |> Enum.each(fn item -> send(owner, {:observed, item}) end)
      end)

    assert_receive {:observed, {:snapshot, _}}, 1000
    [worker] = Map.keys(:sys.get_state(c.session).observers)
    ref = Process.monitor(worker)
    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000

    assert_raise RuntimeError, fn ->
      Enum.each(Client.events(:local, c.id), fn _ -> raise "stop" end)
    end

    assert :sys.get_state(c.session).observers == %{}
    assert {:ok, "ok"} = Norn.prompt(c.id, "ok")
  end
end
