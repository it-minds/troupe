defmodule Troupe.Plane.Repo.Migrations.PersonFormerSubjects do
  @moduledoc """
  The subjects each person was known by before the present one, kept on their row.

  A move leaves the plane's own tables under the new subject, but a daemon holds sessions
  whose logs name the old one, so `me` has to answer it. From here on every move writes it;
  what moved before is read from the audit trail, replayed in order, because one value can
  pass from one person to another and "every `from` whose `to` is this subject" would give
  the second person the first one's history. A removed person's are kept on their tombstone,
  so that none is ever named as somebody else's. It writes no audit row.
  """

  use Ecto.Migration

  @actions ["person.rekey", "person.merge", "person.adopt", "person.remove"]

  def up do
    alter table(:users) do
      add(:former_subjects, {:array, :string}, null: false, default: [])
    end

    alter table(:person_tombstones) do
      add(:former_subjects, {:array, :string}, null: false, default: [])
    end

    create(index(:users, [:former_subjects], using: :gin))

    flush()

    backfill(repo())
  end

  def down do
    drop(index(:users, [:former_subjects]))

    alter table(:person_tombstones) do
      remove(:former_subjects)
    end

    alter table(:users) do
      remove(:former_subjects)
    end
  end

  @doc """
  Write `former_subjects` from the audit trail, on `users` and on `person_tombstones`. Public
  so a test can run it on a trail it wrote itself; the migration is its one caller in
  production.
  """
  @spec backfill(module()) :: :ok
  def backfill(repo) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT action, subject_id, detail FROM audit_events
         WHERE action = ANY($1)
         ORDER BY occurred_at, id
        """,
        [@actions]
      )

    {people, removed} = Enum.reduce(rows, {%{}, %{}}, &replay/2)

    write(repo, "UPDATE users SET former_subjects = $1 WHERE subject = $2", people)
    write(repo, "UPDATE person_tombstones SET former_subjects = $1 WHERE subject = $2", removed)
  end

  defp write(repo, sql, subjects) do
    for {subject, [_ | _] = former} <- subjects, do: repo.query!(sql, [former, subject])
    :ok
  end

  # Each entry is a present subject and the ones its person had, unique and without it:
  # the people still here, and apart from them the removed, whom somebody new under their
  # subject inherits nothing from. Two removed under one subject share what either had.
  defp replay(["person.remove", subject, _detail], {people, removed}) do
    {had, people} = Map.pop(people, subject, [])
    {people, Map.update(removed, subject, had, &Enum.uniq(&1 ++ had))}
  end

  defp replay(row, {people, removed}), do: {moved(row, people), removed}

  defp moved(["person.rekey", _id, %{"from" => from, "to" => to}], people),
    do: move(people, from, to)

  defp moved(["person.merge", _id, %{"subject" => subject, "folded" => folded}], people) do
    Enum.reduce(folded, people, fn %{"subject" => from}, acc -> move(acc, from, subject) end)
  end

  # An adoption that folded nothing moved nobody: the sign-in that follows has its own row.
  defp moved(["person.adopt", _id, %{"folded" => folded} = detail], people)
       when not is_nil(folded) do
    move(people, detail["row_subject"], detail["subject"])
  end

  defp moved(_row, people), do: people

  defp move(people, from, to) when is_binary(from) and is_binary(to) and from != to do
    {had, people} = Map.pop(people, from, [])
    {held, people} = Map.pop(people, to, [])
    Map.put(people, to, (had ++ held ++ [from]) |> Enum.uniq() |> List.delete(to))
  end

  defp move(people, _from, _to), do: people
end
