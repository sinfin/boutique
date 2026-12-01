# frozen_string_literal: true

require "test_helper"

class Boutique::OrderTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  def setup_emails
    site = create(:folio_site)
    Rails.application.load_tasks
    Rake::Task["folio:email_templates:idp_seed"].execute

    Rails.application.routes.default_url_options[:host] = site.domain
    Rails.application.routes.default_url_options[:only_path] = false
  end

  test "revert_cancelation event returns order to correct state" do
    order = create(:boutique_order, :ready_to_be_confirmed)

    {
      confirm: "confirmed",
      pay: "paid",
      dispatch: "dispatched",
      deliver: "delivered",
    }.each do |event, state|
      order.aasm.fire!(event)
      assert_equal state, order.aasm_state

      order.cancel!
      assert_equal "cancelled", order.aasm_state
      assert order.cancelled_at

      order.revert_cancelation!
      assert_equal state, order.aasm_state
      assert_nil order.cancelled_at
    end
  end

  test "confirm" do
    order = create(:boutique_order, :ready_to_be_confirmed)

    assert_nil order.read_attribute(:line_items_price)
    assert_nil order.read_attribute(:shipping_price)
    assert_nil order.read_attribute(:total_price)

    order.confirm!

    assert order.read_attribute(:line_items_price)
    assert order.read_attribute(:shipping_price)
    assert order.read_attribute(:total_price)
  end

  test "wait_for_offline_payment" do
    setup_emails
    order = create(:boutique_order, :confirmed)

    # user invite
    assert_difference("ActionMailer::Base.deliveries.size", 1) do
      perform_enqueued_jobs do
        order.wait_for_offline_payment!
      end
    end
  end

  test "pay" do
    setup_emails
    order = create(:boutique_order, :confirmed, email: "foo@test.test")

    assert_nil order.user
    assert order.primary_address.present?

    # user invite + order confirmation
    assert_difference("ActionMailer::Base.deliveries.size", 2) do
      perform_enqueued_jobs do
        order.pay!
      end
    end

    assert_equal "foo@test.test", order.user.email
    assert order.user.primary_address.present?

    order = create(:boutique_order, :confirmed, :with_user)

    # order confirmation
    assert_difference("ActionMailer::Base.deliveries.size", 1) do
      perform_enqueued_jobs do
        order.pay!
      end
    end
  end

  test "pay with renewed subscription" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true, email: "foo@test.test")
    user = order.user
    active_until = Date.today + 3.days
    subscription = create(:boutique_subscription, user:, active_from: 1.month.ago, active_until:)
    order.update!(renewed_subscription: subscription)

    assert_no_difference("Boutique::Subscription.count") do
      order.pay!
    end

    assert_equal active_until + order.line_items.first.subscription_period.months, subscription.reload.active_until
    assert_equal subscription, order.subscription
  end

  test "pay with renewed but not-active subscription" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true, email: "foo@test.test")
    user = order.user
    active_until = Date.yesterday
    subscription = create(:boutique_subscription, user:, active_from: 1.month.ago, active_until:)
    order.update!(renewed_subscription: subscription)

    assert_difference("user.subscriptions.count", 1) do
      order.pay!
    end

    assert_equal active_until, subscription.reload.active_until
    assert_not_equal subscription, order.subscription
    assert_equal Date.today, order.subscription.reload.active_from.to_date
    assert_equal Date.today + order.line_items.first.subscription_period.months, order.subscription.reload.active_until.to_date
  end

  test "cancel destroys the subscription the order set up" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true)
    order.pay!

    subscription = order.subscription
    assert_not_nil subscription

    assert_difference("Boutique::Subscription.count", -1) do
      order.cancel!
    end

    assert_nil order.subscription
    assert_nil order.reload.subscription
    assert_not Boutique::Subscription.exists?(subscription.id)
  end

  test "cancel keeps a subscription that a later order prolonged" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true)
    order.pay!

    subscription = order.subscription
    active_until = subscription.active_until

    subsequent = create(:boutique_order, :paid,
                        subscription_product: true,
                        user: order.user,
                        subscription:,
                        original_payment: subscription.payment)
    subsequent.line_items.first.update!(subscription_starts_at: active_until)
    subscription.prolong!

    assert_no_difference("Boutique::Subscription.count") do
      order.cancel!
    end

    # the subsequent order paid for a period of its own, so one period is gone
    assert_equal active_until.to_i, subscription.reload.active_until.to_i
    assert subscription.cancelled?
  end

  test "cancel of a subsequent order rolls the prolongation back" do
    subscription = create(:boutique_subscription)
    active_until = subscription.active_until

    subsequent = create(:boutique_order, :paid,
                        subscription_product: true,
                        user: subscription.user,
                        subscription:,
                        original_payment: subscription.payment)
    subsequent.line_items.first.update!(subscription_starts_at: active_until)
    subscription.prolong!

    assert_no_difference("Boutique::Subscription.count") do
      subsequent.cancel!
    end

    subscription.reload
    assert_equal active_until.to_i, subscription.active_until.to_i
    assert subscription.cancelled?
    assert_equal subscription, subsequent.reload.subscription
  end

  test "cancel of a renewing order rolls the prolongation back" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true)
    subscription = create(:boutique_subscription,
                          user: order.user,
                          active_from: 1.month.ago,
                          active_until: 3.days.from_now)
    active_until = subscription.active_until
    order.update!(renewed_subscription: subscription)

    order.pay!
    assert_equal subscription, order.subscription
    assert_operator subscription.reload.active_until, :>, active_until

    assert_no_difference("Boutique::Subscription.count") do
      order.cancel!
    end

    subscription.reload
    assert_equal order.line_items.first.subscription_starts_at.to_i, subscription.active_until.to_i
    assert subscription.cancelled?
  end

  test "cancel does not touch a subscription that is already cancelled" do
    subscription = create(:boutique_subscription, cancelled_at: 2.days.ago)
    cancelled_at = subscription.cancelled_at
    active_until = subscription.active_until

    subsequent = create(:boutique_order, :paid,
                        subscription_product: true,
                        user: subscription.user,
                        subscription:,
                        original_payment: subscription.payment)
    subsequent.line_items.first.update!(subscription_starts_at: active_until)
    subscription.prolong!

    subsequent.cancel!

    subscription.reload
    assert_equal cancelled_at.to_i, subscription.cancelled_at.to_i
    assert_equal active_until.to_i, subscription.active_until.to_i
  end

  test "revert_cancelation sets the subscription up again" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true)
    order.pay!

    subscription = order.subscription
    active_from = subscription.active_from
    active_until = subscription.active_until

    order.cancel!
    assert_nil order.subscription

    assert_difference("Boutique::Subscription.count", 1) do
      order.revert_cancelation!
    end

    restored = order.subscription
    assert_not_nil restored
    assert_not_equal subscription.id, restored.id
    assert_equal active_from.to_i, restored.active_from.to_i
    assert_equal active_until.to_i, restored.active_until.to_i
    assert_not restored.cancelled?

    # the foreign key has to survive the request, not just the callback
    assert_equal restored, order.reload.subscription
  end

  test "revert_cancelation of a subsequent order prolongs the subscription again" do
    subscription = create(:boutique_subscription)
    active_until = subscription.active_until

    subsequent = create(:boutique_order, :paid,
                        subscription_product: true,
                        user: subscription.user,
                        subscription:,
                        original_payment: subscription.payment)
    subsequent.line_items.first.update!(subscription_starts_at: active_until)
    subscription.prolong!
    prolonged_until = subscription.active_until

    subsequent.cancel!
    assert_equal active_until.to_i, subscription.reload.active_until.to_i

    assert_no_difference("Boutique::Subscription.count") do
      subsequent.revert_cancelation!
    end

    subscription.reload
    assert_equal prolonged_until.to_i, subscription.active_until.to_i
    assert_not subscription.cancelled?
  end

  test "revert_cancelation of a renewing order prolongs the subscription again" do
    setup_emails
    order = create(:boutique_order, :confirmed, :with_user, subscription_product: true)
    subscription = create(:boutique_subscription,
                          user: order.user,
                          active_from: 1.month.ago,
                          active_until: 3.days.from_now)
    order.update!(renewed_subscription: subscription)

    order.pay!
    prolonged_until = subscription.reload.active_until

    order.cancel!
    assert_operator subscription.reload.active_until, :<, prolonged_until

    assert_no_difference("Boutique::Subscription.count") do
      order.revert_cancelation!
    end

    subscription.reload
    assert_equal prolonged_until.to_i, subscription.active_until.to_i
    assert_not subscription.cancelled?
  end

  test "revert_cancelation keeps a recurrence the customer had stopped themselves" do
    subscription = create(:boutique_subscription, cancelled_at: 2.days.ago)
    cancelled_at = subscription.cancelled_at
    active_until = subscription.active_until

    subsequent = create(:boutique_order, :paid,
                        subscription_product: true,
                        user: subscription.user,
                        subscription:,
                        original_payment: subscription.payment)
    subsequent.line_items.first.update!(subscription_starts_at: active_until)
    subscription.prolong!
    prolonged_until = subscription.active_until

    subsequent.cancel!
    subsequent.revert_cancelation!

    subscription.reload
    assert_equal prolonged_until.to_i, subscription.active_until.to_i
    assert_equal cancelled_at.to_i, subscription.cancelled_at.to_i
  end

  test "revert_cancelation leaves orders without a subscription alone" do
    order = create(:boutique_order, :confirmed)
    order.cancel!

    assert_no_difference("Boutique::Subscription.count") do
      order.revert_cancelation!
    end

    assert_equal "confirmed", order.aasm_state
    assert_nil order.subscription
  end

  test "discount" do
    order = create(:boutique_order, line_items_count: 1)
    product = order.line_items.first.product

    product.update!(regular_price: 100)

    assert_equal 0, order.discount
    assert_equal 100, order.total_price

    order.assign_voucher_by_code("TEST")

    assert order.errors[:voucher_code]
    assert_nil order.voucher
    assert_equal 0, order.discount
    assert_equal 100, order.total_price

    voucher = create(:boutique_voucher, code: "TEST", discount: 50, published: false)
    order.errors.clear
    order.assign_voucher_by_code("TEST")

    assert order.errors[:voucher_code]
    assert_nil order.voucher
    assert_equal 0, order.discount
    assert_equal 100, order.total_price

    voucher.update_column(:published, true)
    order.errors.clear
    order.assign_voucher_by_code("TEST")

    assert_empty order.errors[:voucher_code]
    assert_equal voucher, order.voucher
    assert_equal 50, order.discount
    assert_equal 50, order.total_price

    product.update!(discounted_price: 75)

    assert_equal 25, order.discount
    assert_equal 50, order.total_price

    product.update!(discounted_price: 25)

    assert_equal 0, order.discount
    assert_equal 25, order.total_price
  end

  test "add_line_item! removes expired voucher in cart mode" do
    order = create(:boutique_order, line_items_count: 1)
    product = order.line_items.first.product
    voucher = create(:boutique_voucher, code: "TEST")
    order.assign_voucher_by_code("TEST")
    assert_equal voucher, order.voucher

    voucher.update_columns(published_until: 1.day.ago)
    order.add_line_item!(product)

    assert_nil order.reload.voucher
    assert_nil order.voucher_code
    assert_equal "TEST", order.removed_voucher_code
  end

  test "add_line_item! keeps voucher relevant to another cart item in cart mode" do
    order = create(:boutique_order, line_items_count: 1)
    voucher = create(:boutique_voucher, code: "TEST", product_code: order.line_items.first.product.code)
    order.assign_voucher_by_code("TEST")

    order.add_line_item!(create(:boutique_product))

    assert_equal voucher, order.reload.voucher
    assert_nil order.removed_voucher_code
  end

  test "add_line_item! removes expired voucher" do
    Boutique.config.stubs(:use_cart_in_orders).returns(false)
    order = create(:boutique_order, line_items_count: 1)
    product = order.line_items.first.product
    voucher = create(:boutique_voucher, code: "TEST")
    order.assign_voucher_by_code("TEST")

    voucher.update_columns(published_until: 1.day.ago)
    order.add_line_item!(product)

    assert_nil order.reload.voucher
    assert_nil order.voucher_code
    assert_equal "TEST", order.removed_voucher_code
  end

  test "add_line_item! removes used up voucher" do
    Boutique.config.stubs(:use_cart_in_orders).returns(false)
    order = create(:boutique_order, line_items_count: 1)
    product = order.line_items.first.product
    voucher = create(:boutique_voucher, code: "TEST", number_of_allowed_uses: 1)
    order.assign_voucher_by_code("TEST")

    voucher.use!
    order.add_line_item!(product)

    assert_nil order.reload.voucher
    assert_equal "TEST", order.removed_voucher_code
  end

  test "add_line_item! removes voucher limited to another product" do
    Boutique.config.stubs(:use_cart_in_orders).returns(false)
    order = create(:boutique_order, line_items_count: 1)
    create(:boutique_voucher, code: "TEST", product_code: order.line_items.first.product.code)
    order.assign_voucher_by_code("TEST")

    order.add_line_item!(create(:boutique_product))

    assert_nil order.reload.voucher
    assert_equal "TEST", order.removed_voucher_code
  end

  test "add_line_item! keeps applicable voucher when product changes" do
    Boutique.config.stubs(:use_cart_in_orders).returns(false)
    order = create(:boutique_order, line_items_count: 1)
    voucher = create(:boutique_voucher, code: "TEST")
    order.assign_voucher_by_code("TEST")

    order.add_line_item!(create(:boutique_product))

    assert_equal voucher, order.reload.voucher
    assert_equal "TEST", order.voucher_code
    assert_nil order.removed_voucher_code
  end

  test "confirm with voucher discount" do
    order = create(:boutique_order, :ready_to_be_confirmed)
    voucher = create(:boutique_voucher, code: "TEST", number_of_allowed_uses: 1)
    order.assign_voucher_by_code("TEST")

    assert_equal 0, voucher.use_count
    assert order.confirm!
    assert_equal 1, voucher.reload.use_count

    order = create(:boutique_order)
    order.assign_voucher_by_code("TEST")

    assert_not order.confirm!
    assert_equal 1, voucher.reload.use_count
  end

  test "order numbers" do
    Boutique::Order.connection.execute("ALTER SEQUENCE boutique_orders_base_number_seq RESTART;")

    travel_to Time.zone.local(2022, 1, 1)
    order = create(:boutique_order, :ready_to_be_confirmed)
    assert_nil order.number

    order.confirm!
    assert_equal "2200001", order.number

    travel_to Time.zone.local(2023, 1, 1)
    order = create(:boutique_order, :ready_to_be_confirmed)
    order.confirm!
    assert_equal "2300002", order.number
  end

  test "invoice numbers" do
    Boutique::Order.connection.execute("ALTER SEQUENCE boutique_orders_invoice_base_number_seq RESTART;")

    travel_to Time.zone.local(2022, 1, 1)
    order = create(:boutique_order, :confirmed)
    assert_nil order.invoice_number

    order.pay!
    assert_equal "2200001", order.invoice_number

    order = create(:boutique_order, :paid)
    assert_equal "2200002", order.invoice_number

    Boutique::Order.stub_any_instance(:invoice_number_prefix, "99") do
      order = create(:boutique_order, :paid)
      assert_equal "992200003", order.invoice_number
    end

    Boutique.config.stub(:invoice_number_with_year_prefix, false) do
      order = create(:boutique_order, :paid)
      assert_equal "00004", order.invoice_number
    end

    travel_to Time.zone.local(2023, 1, 1)
    order = create(:boutique_order, :paid)
    assert_equal "2300001", order.invoice_number

    Boutique.config.stub(:invoice_number_resets_each_year, false) do
      travel_to Time.zone.local(2024, 1, 1)
      order = create(:boutique_order, :paid)
      assert_equal "2400002", order.invoice_number
    end
  end

  test "digital_only order shouldn't validate address" do
    order = create(:boutique_order, :ready_to_be_confirmed)

    assert order.primary_address.present?
    assert order.valid?

    order = create(:boutique_order, :ready_to_be_confirmed, digital_only: true)

    assert_not order.primary_address.present?
    assert order.valid?
  end

  test "event callbacks" do
    order = create(:boutique_order, :ready_to_be_confirmed)

    order.class_eval do
      attr_accessor :last_event

      def after_confirm
        @last_event = :confirm
      end

      def after_pay
        @last_event = :pay
      end
    end

    assert_nil order.last_event
    order.confirm!
    assert_equal order.last_event, :confirm
    order.pay!
    assert_equal order.last_event, :pay
  end

  test "scope by_number_query" do
    order = create(:boutique_order, number: "123456789")
    assert Boutique::Order.by_number_query("1234").exists?(id: order.id)
    assert Boutique::Order.by_number_query("5678").exists?(id: order.id)
    assert_not Boutique::Order.by_number_query("5607").exists?(id: order.id)
  end

  test "scope by_address_identification_number_query" do
    primary_address = create(:folio_address_primary, identification_number: "123456789")
    order = create(:boutique_order, primary_address:)

    assert Boutique::Order.by_address_identification_number_query("1234").exists?(id: order.id)
    assert Boutique::Order.by_address_identification_number_query("5678").exists?(id: order.id)
    assert_not Boutique::Order.by_address_identification_number_query("5607").exists?(id: order.id)
  end

  test "scope by_confirmed_at_range" do
    order = create(:boutique_order, confirmed_at: "1.1.2022 8:00")

    assert Boutique::Order.by_confirmed_at_range("1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_confirmed_at_range("1.1.2022-").exists?(id: order.id)
    assert Boutique::Order.by_confirmed_at_range("1.1.2022-1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_confirmed_at_range("1.1.2021-31.12.2023").exists?(id: order.id)
    assert_not Boutique::Order.by_confirmed_at_range("1.1.2021-31.12.2021").exists?(id: order.id)

    assert Boutique::Order.by_confirmed_at_range("1.1.2022 - ").exists?(id: order.id)
    assert Boutique::Order.by_confirmed_at_range(" - 1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_confirmed_at_range("1.1.2022 - 1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_confirmed_at_range("1.1.2021 - 31.12.2023").exists?(id: order.id)
    assert_not Boutique::Order.by_confirmed_at_range("1.1.2021 - 31.12.2021").exists?(id: order.id)
  end

  test "scope by_paid_at_range" do
    order = create(:boutique_order, paid_at: "1.1.2022 8:00")

    assert Boutique::Order.by_paid_at_range("1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_paid_at_range("1.1.2022-").exists?(id: order.id)
    assert Boutique::Order.by_paid_at_range("1.1.2022-1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_paid_at_range("1.1.2021-31.12.2023").exists?(id: order.id)
    assert_not Boutique::Order.by_paid_at_range("1.1.2021-31.12.2021").exists?(id: order.id)

    assert Boutique::Order.by_paid_at_range("1.1.2022 - ").exists?(id: order.id)
    assert Boutique::Order.by_paid_at_range(" - 1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_paid_at_range("1.1.2022 - 1.1.2022").exists?(id: order.id)
    assert Boutique::Order.by_paid_at_range("1.1.2021 - 31.12.2023").exists?(id: order.id)
    assert_not Boutique::Order.by_paid_at_range("1.1.2021 - 31.12.2021").exists?(id: order.id)
  end

  test "scope by_subscription_state" do
    active_subscription = create(:boutique_subscription,
                                 active_from: 1.month.ago,
                                 active_until: 1.month.from_now)

    inactive_subscription = create(:boutique_subscription,
                                   active_from: 1.month.ago,
                                   active_until: 2.weeks.ago)

    order = create(:boutique_order)

    assert_not Boutique::Order.by_subscription_state("active").exists?(id: order.id)
    assert_not Boutique::Order.by_subscription_state("inactive").exists?(id: order.id)
    assert Boutique::Order.by_subscription_state("none").exists?(id: order.id)

    order.update!(subscription: active_subscription)

    assert Boutique::Order.by_subscription_state("active").exists?(id: order.id)
    assert_not Boutique::Order.by_subscription_state("inactive").exists?(id: order.id)
    assert_not Boutique::Order.by_subscription_state("none").exists?(id: order.id)

    order.update!(subscription: inactive_subscription)

    assert_not Boutique::Order.by_subscription_state("active").exists?(id: order.id)
    assert Boutique::Order.by_subscription_state("inactive").exists?(id: order.id)
    assert_not Boutique::Order.by_subscription_state("none").exists?(id: order.id)
  end

  test "scope by_subsequent_subscription" do
    original_payment = create(:boutique_payment)

    active_subscription = create(:boutique_subscription,
                                 active_from: 1.month.ago,
                                 active_until: 1.month.from_now)

    order = create(:boutique_order)

    assert_not Boutique::Order.by_subsequent_subscription("new").exists?(id: order.id)
    assert_not Boutique::Order.by_subsequent_subscription("subsequent").exists?(id: order.id)

    order.update!(subscription: active_subscription)

    assert Boutique::Order.by_subsequent_subscription("new").exists?(id: order.id)
    assert_not Boutique::Order.by_subsequent_subscription("subsequent").exists?(id: order.id)

    order.update!(original_payment:)

    assert_not Boutique::Order.by_subsequent_subscription("new").exists?(id: order.id)
    assert Boutique::Order.by_subsequent_subscription("subsequent").exists?(id: order.id)
  end

  test "scope by_intro_pricing" do
    free_order = create(:boutique_order,
                        line_items: [create(:boutique_line_item, intro_duration_months: 3, unit_price: 0)])

    discounted_order = create(:boutique_order,
                              line_items: [create(:boutique_line_item, intro_duration_months: 3, unit_price: 100)])

    regular_order = create(:boutique_order,
                           line_items: [create(:boutique_line_item, unit_price: 500)])

    assert Boutique::Order.by_intro_pricing("free").exists?(id: free_order.id)
    assert_not Boutique::Order.by_intro_pricing("free").exists?(id: discounted_order.id)
    assert_not Boutique::Order.by_intro_pricing("free").exists?(id: regular_order.id)

    assert_not Boutique::Order.by_intro_pricing("discounted").exists?(id: free_order.id)
    assert Boutique::Order.by_intro_pricing("discounted").exists?(id: discounted_order.id)
    assert_not Boutique::Order.by_intro_pricing("discounted").exists?(id: regular_order.id)

    assert_not Boutique::Order.by_intro_pricing("regular").exists?(id: free_order.id)
    assert_not Boutique::Order.by_intro_pricing("regular").exists?(id: discounted_order.id)
    assert Boutique::Order.by_intro_pricing("regular").exists?(id: regular_order.id)
  end

  test "scope by_product_id" do
    target_product = create(:boutique_product)
    line_item = create(:boutique_line_item, product: target_product)
    order = create(:boutique_order, line_items: [line_item])

    other_product = create(:boutique_product)

    assert Boutique::Order.by_product_id(target_product.id).exists?(id: order.id)
    assert_not Boutique::Order.by_product_id(other_product.id).exists?(id: order.id)
  end

  test "scope by_number_range_from" do
    order = create(:boutique_order, number: "123456789")
    assert Boutique::Order.by_number_range_from("1").exists?(id: order.id)
    assert Boutique::Order.by_number_range_from("123456789").exists?(id: order.id)
    assert_not Boutique::Order.by_number_range_from("223456789").exists?(id: order.id)
  end

  test "scope by_number_range_to" do
    order = create(:boutique_order, number: "123456789")
    assert_not Boutique::Order.by_number_range_to("1").exists?(id: order.id)
    assert Boutique::Order.by_number_range_to("123456789").exists?(id: order.id)
    assert Boutique::Order.by_number_range_to("223456789").exists?(id: order.id)
  end

  test "scope by_total_price_range_from" do
    order = create(:boutique_order, total_price: 199)

    assert Boutique::Order.by_total_price_range_from(0).exists?(id: order.id)
    assert Boutique::Order.by_total_price_range_from(1).exists?(id: order.id)
    assert Boutique::Order.by_total_price_range_from(199).exists?(id: order.id)
    assert_not Boutique::Order.by_total_price_range_from(200).exists?(id: order.id)
  end

  test "scope by_total_price_range_to" do
    order = create(:boutique_order, total_price: 199)

    assert_not Boutique::Order.by_total_price_range_to(0).exists?(id: order.id)
    assert_not Boutique::Order.by_total_price_range_to(1).exists?(id: order.id)
    assert Boutique::Order.by_total_price_range_to(199).exists?(id: order.id)
    assert Boutique::Order.by_total_price_range_to(200).exists?(id: order.id)
  end

  test "scope by_voucher_title" do
    voucher = create(:boutique_voucher, title: "voucher title")
    order = create(:boutique_order, total_price: 199)

    assert_not Boutique::Order.by_voucher_title("voucher").exists?(id: order.id)
    assert_not Boutique::Order.by_voucher_title("vouc tit").exists?(id: order.id)
    assert_not Boutique::Order.by_voucher_title("tit").exists?(id: order.id)
    assert_not Boutique::Order.by_voucher_title("xaxa").exists?(id: order.id)

    order.update!(voucher:)

    assert Boutique::Order.by_voucher_title("voucher").exists?(id: order.id)
    assert Boutique::Order.by_voucher_title("vouc tit").exists?(id: order.id)
    assert Boutique::Order.by_voucher_title("tit").exists?(id: order.id)
    assert_not Boutique::Order.by_voucher_title("xaxa").exists?(id: order.id)
  end

  test "scope by_primary_address_country_code" do
    cz_address = create(:folio_address_primary, country_code: "CZ")
    sk_address = create(:folio_address_primary, country_code: "SK")
    order = create(:boutique_order)

    assert_not Boutique::Order.by_primary_address_country_code("CZ").exists?(id: order.id)
    assert_not Boutique::Order.by_primary_address_country_code("SK").exists?(id: order.id)
    assert Boutique::Order.by_primary_address_country_code("other").exists?(id: order.id)

    order.update!(primary_address: cz_address)

    assert Boutique::Order.by_primary_address_country_code("CZ").exists?(id: order.id)
    assert_not Boutique::Order.by_primary_address_country_code("SK").exists?(id: order.id)
    assert_not Boutique::Order.by_primary_address_country_code("other").exists?(id: order.id)

    order.update!(primary_address: sk_address)

    assert_not Boutique::Order.by_primary_address_country_code("CZ").exists?(id: order.id)
    assert Boutique::Order.by_primary_address_country_code("SK").exists?(id: order.id)
    assert_not Boutique::Order.by_primary_address_country_code("other").exists?(id: order.id)
  end

  test "scope by_non_pending_order_count_range_from" do
    user_a = create(:folio_user)
    user_b = create(:folio_user)

    order_a = create(:boutique_order, :confirmed, user: user_a)
    order_b_1 = create(:boutique_order, :confirmed, user: user_b)
    order_b_2 = create(:boutique_order, :confirmed, user: user_b)
    order_b_3 = create(:boutique_order, :confirmed, user: user_b)

    assert Boutique::Order.by_non_pending_order_count_range_from(0).exists?(id: order_a.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(0).exists?(id: order_b_1.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(0).exists?(id: order_b_2.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(0).exists?(id: order_b_3.id)

    assert Boutique::Order.by_non_pending_order_count_range_from(1).exists?(id: order_a.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(1).exists?(id: order_b_1.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(1).exists?(id: order_b_2.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(1).exists?(id: order_b_3.id)

    assert_not Boutique::Order.by_non_pending_order_count_range_from(3).exists?(id: order_a.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(3).exists?(id: order_b_1.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(3).exists?(id: order_b_2.id)
    assert Boutique::Order.by_non_pending_order_count_range_from(3).exists?(id: order_b_3.id)

    assert_not Boutique::Order.by_non_pending_order_count_range_from(4).exists?(id: order_a.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_from(4).exists?(id: order_b_1.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_from(4).exists?(id: order_b_2.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_from(4).exists?(id: order_b_3.id)
  end

  test "scope by_non_pending_order_count_range_to" do
    user_a = create(:folio_user)
    user_b = create(:folio_user)

    order_a = create(:boutique_order, :confirmed, user: user_a)
    order_b_1 = create(:boutique_order, :confirmed, user: user_b)
    order_b_2 = create(:boutique_order, :confirmed, user: user_b)
    order_b_3 = create(:boutique_order, :confirmed, user: user_b)

    assert_not Boutique::Order.by_non_pending_order_count_range_to(0).exists?(id: order_a.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_to(0).exists?(id: order_b_1.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_to(0).exists?(id: order_b_2.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_to(0).exists?(id: order_b_3.id)

    assert Boutique::Order.by_non_pending_order_count_range_to(1).exists?(id: order_a.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_to(1).exists?(id: order_b_1.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_to(1).exists?(id: order_b_2.id)
    assert_not Boutique::Order.by_non_pending_order_count_range_to(1).exists?(id: order_b_3.id)

    assert Boutique::Order.by_non_pending_order_count_range_to(3).exists?(id: order_a.id)
    assert Boutique::Order.by_non_pending_order_count_range_to(3).exists?(id: order_b_1.id)
    assert Boutique::Order.by_non_pending_order_count_range_to(3).exists?(id: order_b_2.id)
    assert Boutique::Order.by_non_pending_order_count_range_to(3).exists?(id: order_b_3.id)

    assert Boutique::Order.by_non_pending_order_count_range_to(4).exists?(id: order_a.id)
    assert Boutique::Order.by_non_pending_order_count_range_to(4).exists?(id: order_b_1.id)
    assert Boutique::Order.by_non_pending_order_count_range_to(4).exists?(id: order_b_2.id)
    assert Boutique::Order.by_non_pending_order_count_range_to(4).exists?(id: order_b_3.id)
  end

  test "scope by_query - name" do
    order = create(:boutique_order, first_name: "foo", last_name: "bar")

    assert Boutique::Order.by_query("foo bar").exists?(id: order.id)
    assert Boutique::Order.by_query("foo").exists?(id: order.id)
    assert Boutique::Order.by_query("bar").exists?(id: order.id)
    assert Boutique::Order.by_query("fo").exists?(id: order.id)
    assert Boutique::Order.by_query("ba").exists?(id: order.id)
    assert_not Boutique::Order.by_query("xaxa").exists?(id: order.id)
  end

  test "scope by_query - email" do
    order = create(:boutique_order, email: "foo@bar.baz")

    assert Boutique::Order.by_query("foo").exists?(id: order.id)
    assert Boutique::Order.by_query("fo").exists?(id: order.id)
    assert Boutique::Order.by_query("foo@bar.baz").exists?(id: order.id)
    assert_not Boutique::Order.by_query("xaxa").exists?(id: order.id)
  end

  test "validate gift_recipient_notification_scheduled_for" do
    I18n.with_locale(:en) do
      order = build(:boutique_order)
      assert order.valid?

      order.gift_recipient_notification_scheduled_for = 1.day.ago
      assert order.valid?

      order.force_gift_recipient_notification_scheduled_for_validation = true
      assert_not order.valid?
      assert_equal ["cannot be in the past"], order.errors[:gift_recipient_notification_scheduled_for]

      order.gift_recipient_notification_scheduled_for = 1.minute.from_now
      assert order.valid?
    end
  end

  test "validate gift_recipient_email format (rejects invalid, accepts valid)" do
    I18n.with_locale(:en) do
      order = create(:boutique_order, :confirmed, :gift, gift_recipient_email: "valid@test.test")
      assert order.valid?

      order.gift_recipient_email = "invalid with space@test.test"
      assert_not order.valid?
      assert order.errors.added?(:gift_recipient_email, :invalid, value: "invalid with space@test.test")
    end
  end

  test "email is downcased, stripped and validated" do
    I18n.with_locale(:en) do
      user = create(:folio_user, email: "test@test.test")

      order = create(:boutique_order, :ready_to_be_confirmed, email: "foo@test.test")
      assert order.confirm!

      order = create(:boutique_order, :ready_to_be_confirmed, email: " Test@test.test ")
      assert_equal "test@test.test", order.email
      assert_not order.confirm!
      assert_equal ["is already registered"], order.errors[:email]

      order.user = user
      assert order.confirm!
    end
  end

  test "validates pickup_point_id if required" do
    I18n.with_locale(:en) do
      order = create(:boutique_order, :confirmed)
      assert order.valid?

      zasilkovna = create(:boutique_shipping_method_zasilkovna_pickup_point)
      order.update(shipping_method: zasilkovna)

      assert_not order.valid?
      assert_equal ["can't be blank"], order.errors[:pickup_point_id]

      order.update!(pickup_point_id: "123")
      assert order.valid?
    end
  end

  test "zero_amount_authorization? for a free introductory subscription" do
    order = intro_order(intro_price: 0)

    assert_equal 0, order.total_price
    assert order.zero_amount_authorization?

    # the recurring payment consent has to be offered even though nothing is
    # charged now, otherwise there would be no card to charge later
    assert order.recurrent_payment_available?
  end

  test "zero_amount_authorization? is false for a discounted introductory price" do
    order = intro_order(intro_price: 49)

    assert_equal 49, order.total_price
    assert_not order.zero_amount_authorization?
  end

  test "zero_amount_authorization? is false without an introductory price" do
    order = intro_order(intro_price: nil)

    assert_equal 149, order.total_price
    assert_not order.zero_amount_authorization?
  end

  test "zero_amount_authorization? ignores an order made free by a voucher" do
    order = intro_order(intro_price: nil)
    create(:boutique_voucher, code: "FREE", discount: 100, discount_in_percentages: true)
    order.assign_voucher_by_code("FREE")

    assert_equal 0, order.total_price
    assert_not order.zero_amount_authorization?
    assert_not order.recurrent_payment_available?
  end

  test "a free introductory order gets no invoice number" do
    order = intro_order(intro_price: 0)

    assert order.confirm!, "order not confirmed: #{order.errors.full_messages.to_sentence}"
    order.pay!

    assert_nil order.invoice_number
    assert order.paid?
  end

  test "a discounted introductory order is invoiced as usual" do
    order = intro_order(intro_price: 49)

    assert order.confirm!, "order not confirmed: #{order.errors.full_messages.to_sentence}"
    order.pay!

    assert_not_nil order.invoice_number
  end

  test "a voucher does not discount the introductory price a second time" do
    order = intro_order(intro_price: 49)
    create(:boutique_voucher, code: "HALF", discount: 50, discount_in_percentages: true)
    order.assign_voucher_by_code("HALF")

    # half of the regular 149 is less than the 100 the introductory price
    # already saves, so nothing is left for the voucher. Were it counted twice
    # the order would come out free and skip the gateway - and with it the
    # recurrence the subscription is built on.
    assert_equal 0, order.discount
    assert_equal 49, order.total_price
  end

  test "a voucher bigger than the introductory reduction still applies" do
    order = intro_order(intro_price: 49)
    create(:boutique_voucher, code: "MOST", discount: 80, discount_in_percentages: true)
    order.assign_voucher_by_code("MOST")

    # 80 % of 149 is 119, of which the introductory price covers 100
    assert_equal 19, order.discount
    assert_equal 30, order.total_price
  end

  private
    def intro_order(intro_price:, intro_duration_months: 2)
      product = create(:boutique_product_subscription,
                       regular_price: 149,
                       subscription_period: 1,
                       intro_enabled: intro_price.present?,
                       intro_price:,
                       intro_duration_months: intro_price.present? ? intro_duration_months : nil)

      order = create(:boutique_order, :ready_to_be_confirmed, :with_user, line_items_count: 0)
      order.line_items << build(:boutique_line_item, product:, order:)
      order.save!
      order
    end
end
