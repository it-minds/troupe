defmodule Troupe.Plane.Identity.User do
  @moduledoc """
  A person, as the identity provider describes them.

  `subject` — the claim `subject_claim` names, the IdP's `sub` unless a deployment says
  otherwise (Decision 751) — is the identity. Email and display name are labels that
  change when people marry, move team, or correct a typo, and a system that keyed on
  either would lose track of them when they did.

  Nothing the *provider* owns is editable in Troupe. Users arrive by SCIM push or are
  created just in time at login, and both paths write the same row. `budget_micros` is
  the exception and is deliberately not among them: a spend ceiling is Troupe's opinion
  about somebody, not the provider's, and a SCIM push that reset it every night would be
  a cap that lasted until the next sync.

  A service principal is handed around as one of these too, with `kind: "service"` and
  no row behind it: `id` is nil and `principal` carries the record. Everything that
  answers "what may this caller do" — grants, teams, visibility — takes a `%User{}`, and
  a principal that were a second struct would need a second copy of every one of those
  functions. The two virtual fields are the whole of the difference.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "users" do
    field(:subject, :string)
    field(:external_id, :string)

    # SCIM's `userName`, as the provider last sent it: what its filter asks for before it
    # creates or changes somebody. A label, like the email; with an `externalId` beside
    # it, it is not the subject (Decision 754).
    field(:user_name, :string)

    field(:email, :string)
    field(:display_name, :string)
    field(:active, :boolean, default: true)

    # This person's name at the key manager (Decision 755): set when they are first known
    # and changed by nothing afterwards, a re-key included, so what is stored under it is
    # found again. Not in `changeset/2`, which is what SCIM and a login write.
    field(:kms_name, :string)

    # The subjects this person was known by before the present one, written where they are
    # moved and nowhere else, so `me` can name them to their daemon. Not in `changeset/2`,
    # as `kms_name` is not.
    field(:former_subjects, {:array, :string}, default: [])

    # This person's own spend ceiling, in millionths, across every team they are in, per
    # calendar month in UTC. Zero and `nil` both mean no ceiling: somebody who has never
    # been given one should not be unable to work.
    field(:budget_micros, :integer)

    # `"user"` for a person, `"service"` for a principal; never persisted, because a
    # principal has its own table and a person's kind is implied by having a row here.
    field(:kind, :string, virtual: true, default: "user")
    field(:principal, :any, virtual: true)

    many_to_many(:groups, Troupe.Plane.Identity.Group,
      join_through: Troupe.Plane.Identity.Membership,
      on_replace: :delete
    )

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(user, attrs) do
    user
    |> cast(attrs, [:subject, :external_id, :user_name, :email, :display_name, :active])
    |> validate_required([:subject])
    |> unique_constraint(:subject)
    # One person per `externalId`: a push that would give a second row the
    # value is refused rather than raised.
    |> unique_constraint(:external_id)
    |> unique_constraint(:kms_name)
  end

  @doc """
  This person's name at the key manager: the segment under `troupe/people/` their
  credentials for person-mode MCP servers and their private sessions' data keys are kept
  under (Decision 755). Whatever asks the key manager for a person takes it from here.

  A row without one, written by a replica of the release before during a rollout, and a
  principal, which has no row, are their subject, which is what the name was before it
  was a column.
  """
  @spec kms_name(t()) :: String.t()
  def kms_name(%__MODULE__{kms_name: name}) when is_binary(name), do: name
  def kms_name(%__MODULE__{subject: subject}), do: subject

  @doc """
  The name a person who is first known by `subject` is given at the key manager: the subject,
  with `/`, `*` and `+` written as `_2F`, `_2A` and `_2B`. OpenBao 2.6 and later refuse those
  three in a policy templated on a name, so a person named by one of them could reach nothing.
  Every other subject is its own name. Two subjects can reach one name, which the caller
  answers for, as it does for any name already taken.
  """
  @spec name_for(String.t()) :: String.t()
  def name_for(subject),
    do: String.replace(subject, ["/", "*", "+"], &("_" <> Base.encode16(&1)))

  @doc """
  Set or clear this person's own ceiling.

  Separate from `changeset/2` on purpose: that one is what SCIM and a login write, and a
  cap that could arrive through the same door would be a cap the next provider push
  silently reset.
  """
  @spec budget_changeset(t(), map()) :: Ecto.Changeset.t()
  def budget_changeset(user, attrs) do
    user
    |> cast(attrs, [:budget_micros])
    |> validate_number(:budget_micros, greater_than_or_equal_to: 0)
  end
end
