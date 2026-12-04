import Config

config :yex_spike, YexSpike.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT", "4353"))],
  server: true,
  secret_key_base: String.duplicate("spike-only-not-a-secret-", 4),
  pubsub_server: YexSpike.PubSub,
  check_origin: false,
  code_reloader: false

config :phoenix, :json_library, Jason
config :logger, level: :info
