# Memory per document: N processes, each holding one Yex.Doc with a Y.Text built one of
# two ways, and the VM's resident set measured before and after.
#
#     mix run --no-start scripts/memory.exs <n> <pasted|keys|typed> <chars>
#
# "keys" types one character at a time, moving the cursor every 50 (a person typing);
# "typed" builds the text from 5-character inserts at random places (a heavy history);
# "pasted" inserts it in one go. RSS counts the NIF's Rust heap, which :erlang.memory does not.

[n, shape, chars] = System.argv()
n = String.to_integer(n)
rounds = String.to_integer(System.get_env("ROUNDS", "1"))
chars = String.to_integer(chars)
Application.ensure_all_started(:y_ex)

rss = fn ->
  [_, kb] = Regex.run(~r/VmRSS:\s+(\d+) kB/, File.read!("/proc/self/status"))
  String.to_integer(kb)
end

build = fn ->
  doc = Yex.Doc.new()
  text = Yex.Doc.get_text(doc, "codemirror")

  case shape do
    "pasted" ->
      Yex.Text.insert(text, 0, String.duplicate("abcd\n", div(chars, 5)))

    "keys" ->
      Enum.reduce(1..chars, 0, fn i, at ->
        at = if rem(i, 50) == 1, do: :rand.uniform(Yex.Text.length(text) + 1) - 1, else: at
        Yex.Text.insert(text, at, "a")
        at + 1
      end)

    "typed" ->
      for _ <- 1..div(chars, 5) do
        len = Yex.Text.length(text)
        Yex.Text.insert(text, :rand.uniform(len + 1) - 1, "abcd\n")
      end
  end

  {:ok, update} = Yex.encode_state_as_update(doc)

  # RELOAD=1 keeps what a restart would hold: a fresh document built from the update.
  if System.get_env("RELOAD") == "1" do
    Yex.Doc.destroy(doc)
    fresh = Yex.Doc.new()
    :ok = Yex.apply_update(fresh, update)
    {fresh, byte_size(update)}
  else
    {doc, byte_size(update)}
  end
end

:erlang.garbage_collect()
Process.sleep(200)
r00 = rss.()

for round <- 1..rounds do
  r0 = rss.()
  e0 = :erlang.memory(:total)
  parent = self()
  t0 = System.monotonic_time(:millisecond)

  pids =
    for _ <- 1..n do
      spawn(fn ->
        {_doc, size} = build.()
        :erlang.garbage_collect()
        send(parent, {:built, self(), size})

        receive do
          :stop -> :ok
        end
      end)
    end

  sizes =
    for _ <- pids,
        do:
          (receive do
             {:built, _, s} -> s
           end)

  ms = System.monotonic_time(:millisecond) - t0
  Process.sleep(500)
  r1 = rss.()
  e1 = :erlang.memory(:total)
  procs = Enum.map(pids, fn p -> elem(Process.info(p, :memory), 1) end)

  IO.puts(
    "n=#{n} shape=#{shape} chars=#{chars} build_ms=#{ms} " <>
      "rss_delta_kb=#{r1 - r0} rss_per_doc_kb=#{Float.round((r1 - r0) / n, 1)} " <>
      "beam_per_doc_kb=#{Float.round((e1 - e0) / n / 1024, 1)} " <>
      "process_heap_kb=#{Float.round(Enum.sum(procs) / n / 1024, 1)} " <>
      "encoded_update_bytes=#{Enum.at(sizes, 0)}"
  )

  Enum.each(pids, &send(&1, :stop))
  Process.sleep(500)
  :erlang.garbage_collect()
  IO.puts("round #{round} after stop: rss_delta_kb=#{rss.() - r0}, since start #{rss.() - r00}")
end
