require "json"

module EmailValidation
  # Models read the API's JSON (unknown fields ignored, unknown vocabulary kept as the raw string) and `to_json`
  # writes it back with the API's names, in the API's order, `null` fields kept. Times stay the API's ISO 8601 strings.
  @[JSON::Serializable::Options(emit_nulls: true)]
  struct ValidationResult
    include JSON::Serializable
    getter email : String
    getter status : String
    getter reason : String
    getter action : String
    getter account : String?
    getter domain : String?
    getter did_you_mean : String?
    getter free_email : Bool?
    getter role_account : Bool?
    getter disposable : Bool?
    getter catch_all_domain : Bool?
    getter mx_found : Bool?
    getter mx_record : String?
    getter smtp_provider : String?
    getter domain_age_days : Int64?
    getter processed_at : String
    getter credits_used : Int64
    getter request_id : String
  end

  struct CreditLot
    include JSON::Serializable
    getter remaining : Int64
    getter expires_at : String
  end

  struct Credits
    include JSON::Serializable
    getter balance : Int64
    getter debt : Int64
    getter pending : Int64
    getter lots : Array(CreditLot)
  end

  struct StatusCounts
    include JSON::Serializable
    getter valid : Int64
    getter invalid : Int64
    getter catch_all : Int64
    getter unknown : Int64
    getter disposable : Int64
  end

  struct UsageTotals
    include JSON::Serializable
    getter credits_used : Int64
    getter by_status : StatusCounts
  end

  struct UsageDay
    include JSON::Serializable
    getter date : String
    getter credits_used : Int64
    getter by_status : StatusCounts
  end

  @[JSON::Serializable::Options(emit_nulls: true)]
  struct UsageByKey
    include JSON::Serializable
    getter key_id : String
    getter name : String?
    getter last4 : String?
    getter credits_used : Int64
  end

  struct UsageResponse
    include JSON::Serializable
    getter from : String
    getter to : String
    # `day` or `key`.
    getter group_by : String
    getter totals : UsageTotals
    getter items : Array(UsageDay) | Array(UsageByKey)

    # The items of a `group_by: "day"` answer (empty for `key`).
    def days : Array(UsageDay)
      group_by == "day" ? (items.as?(Array(UsageDay)) || [] of UsageDay) : [] of UsageDay
    end

    # The items of a `group_by: "key"` answer (empty for `day`).
    def keys : Array(UsageByKey)
      group_by == "key" ? (items.as?(Array(UsageByKey)) || [] of UsageByKey) : [] of UsageByKey
    end
  end

  @[JSON::Serializable::Options(emit_nulls: true)]
  struct BulkJob
    include JSON::Serializable
    getter id : String
    getter status : String
    getter filename : String?
    getter total_rows : Int64?
    getter unique_emails : Int64?
    getter duplicates : Int64?
    getter syntax_invalid : Int64?
    getter local_answered : Int64?
    getter processed : Int64
    getter credits_reserved : Int64
    getter credits_charged : Int64
    # Status => count, exactly the keys the API sent (a status this version does not know included).
    getter counts : Hash(String, Int64)
    getter error_code : String?
    getter webhook_endpoint_id : String?
    getter created_at : String
    getter started_at : String?
    getter finished_at : String?
    getter expires_at : String

    def terminal? : Bool
      TERMINAL_BULK_JOB_STATUSES.includes?(status)
    end
  end

  struct ServiceComponents
    include JSON::Serializable
    getter website : String
    getter api : String
    getter bulk : String
    getter sign_in : String
    getter payments : String
    getter support : String
  end

  struct ServiceStatus
    include JSON::Serializable
    # `operational`, `degraded` or `outage`.
    getter status : String
    getter components : ServiceComponents
    getter updated_at : String
  end

  # A verified webhook delivery: any JSON object (`type`, `timestamp` and `data` for the known events).
  struct WebhookEvent
    getter json : Hash(String, JSON::Any)

    def initialize(@json : Hash(String, JSON::Any))
    end

    def type : String?
      json["type"]?.try(&.as_s?)
    end

    def timestamp : String?
      json["timestamp"]?.try(&.as_s?)
    end

    def data : JSON::Any?
      json["data"]?
    end

    def to_json(builder : JSON::Builder) : Nil
      json.to_json(builder)
    end
  end
end
