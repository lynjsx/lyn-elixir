alias Lyn.Db.{Schema, Table}

%{
  up: fn ->
    Schema.create(
      "coop_state",
      fn t ->
        t
        |> Table.string("key")
        |> Table.unique_col()
        |> Table.json("value")
      end,
      if_not_exists: true
    )

    Schema.create(
      "sessions",
      fn t ->
        t
        |> Table.string("sid")
        |> Table.unique_col()
        |> Table.integer("member_id")
        |> Table.nullable()
        |> Table.string("created_at")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "members",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("member_no")
        |> Table.nullable()
        |> Table.string("full_name")
        |> Table.nullable()
        |> Table.string("email")
        |> Table.nullable()
        |> Table.string("status")
        |> Table.nullable()
        |> Table.boolean("is_director")
        |> Table.default(false)
        |> Table.string("board_role")
        |> Table.nullable()
        |> Table.boolean("is_employee")
        |> Table.default(false)
        |> Table.string("staff_role")
        |> Table.nullable()
        |> Table.float("share_capital")
        |> Table.default(0)
        |> Table.float("savings_balance")
        |> Table.default(0)
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "loan_configs",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("code")
        |> Table.nullable()
        |> Table.string("name")
        |> Table.nullable()
        |> Table.string("category")
        |> Table.nullable()
        |> Table.float("interest_rate")
        |> Table.default(0)
        |> Table.float("max_amount")
        |> Table.default(0)
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "loans",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("loan_no")
        |> Table.nullable()
        |> Table.integer("member_id")
        |> Table.nullable()
        |> Table.integer("config_id")
        |> Table.nullable()
        |> Table.float("principal")
        |> Table.default(0)
        |> Table.float("balance")
        |> Table.default(0)
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "co_maker_requests",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.integer("loan_id")
        |> Table.nullable()
        |> Table.integer("co_maker_id")
        |> Table.nullable()
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "store_products",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("sku")
        |> Table.nullable()
        |> Table.string("name")
        |> Table.nullable()
        |> Table.string("category")
        |> Table.nullable()
        |> Table.float("price")
        |> Table.default(0)
        |> Table.integer("stock")
        |> Table.default(0)
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "store_orders",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("order_no")
        |> Table.nullable()
        |> Table.integer("member_id")
        |> Table.nullable()
        |> Table.float("total")
        |> Table.default(0)
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "petty_cash_vouchers",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("voucher_no")
        |> Table.nullable()
        |> Table.float("amount")
        |> Table.default(0)
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "petty_cash_replenishments",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.float("amount")
        |> Table.default(0)
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "board_resolutions",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("resolution_no")
        |> Table.nullable()
        |> Table.string("title")
        |> Table.nullable()
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "raffles",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.string("title")
        |> Table.nullable()
        |> Table.float("ticket_price")
        |> Table.default(0)
        |> Table.string("status")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "savings_txns",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.integer("member_id")
        |> Table.nullable()
        |> Table.string("type")
        |> Table.nullable()
        |> Table.float("amount")
        |> Table.default(0)
        |> Table.float("balance_after")
        |> Table.default(0)
        |> Table.string("created_at")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )

    Schema.create(
      "audit_logs",
      fn t ->
        t
        |> Table.integer("id")
        |> Table.unique_col()
        |> Table.integer("actor_id")
        |> Table.nullable()
        |> Table.string("action")
        |> Table.nullable()
        |> Table.string("entity")
        |> Table.nullable()
        |> Table.string("created_at")
        |> Table.nullable()
        |> Table.json("payload")
      end,
      if_not_exists: true
    )
  end,
  down: fn ->
    for table <- [
          "audit_logs",
          "savings_txns",
          "raffles",
          "board_resolutions",
          "petty_cash_replenishments",
          "petty_cash_vouchers",
          "store_orders",
          "store_products",
          "co_maker_requests",
          "loans",
          "loan_configs",
          "members",
          "sessions",
          "coop_state"
        ] do
      Schema.drop_if_exists(table)
    end
  end
}
