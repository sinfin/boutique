# frozen_string_literal: true

class Boutique::Order < Boutique::ApplicationRecord
  include AASM
  include Folio::HasAddresses
  include Folio::HasSecretHash

  EVENT_CALLBACKS = %i[before_confirm
                       after_confirm
                       before_pay
                       after_pay
                       before_dispatch
                       after_dispatch
                       before_deliver
                       after_deliver
                       before_cancel
                       after_cancel
                       before_revert_cancelation
                       after_revert_cancelation]

  MAILER_ACTIONS = %i[paid
                      paid_subsequent]

  belongs_to :user, class_name: "Folio::User",
                    foreign_key: :folio_user_id,
                    inverse_of: :orders,
                    optional: true

  belongs_to :gift_recipient, class_name: "Folio::User",
                              foreign_key: :gift_recipient_id,
                              optional: true

  belongs_to :site, class_name: "Folio::Site",
                    optional: true

  belongs_to :shipping_method, class_name: "Boutique::ShippingMethod",
                               inverse_of: :order,
                               optional: true

  belongs_to :subscription, class_name: "Boutique::Subscription",
                            foreign_key: :boutique_subscription_id,
                            inverse_of: :orders,
                            optional: true

  belongs_to :renewed_subscription, class_name: "Boutique::Subscription",
                                    optional: true

  belongs_to :original_payment, class_name: "Boutique::Payment",
                                foreign_key: :original_payment_id,
                                inverse_of: :subsequent_orders,
                                optional: true

  belongs_to :voucher, class_name: "Boutique::Voucher",
                       foreign_key: :boutique_voucher_id,
                       inverse_of: :orders,
                       optional: true

  has_many :line_items, -> { ordered },
                        class_name: "Boutique::LineItem",
                        foreign_key: :boutique_order_id,
                        counter_cache: :line_items_count,
                        dependent: :destroy,
                        inverse_of: :order

  accepts_nested_attributes_for :line_items

  has_many :payments, -> { ordered },
                      class_name: "Boutique::Payment",
                      foreign_key: :boutique_order_id,
                      dependent: :destroy,
                      inverse_of: :order

  has_one :paid_payment, -> { paid },
                         class_name: "Boutique::Payment",
                         foreign_key: :boutique_order_id

  scope :ordered, -> { order(base_number: :desc, id: :desc) }
  scope :except_pending, -> { where.not(aasm_state: "pending") }
  scope :except_subsequent, -> { where(original_payment_id: nil) }
  scope :with_invoice, -> { where.not(invoice_number: nil) }

  scope :ordered_by_total_price_asc, -> {
    order(line_items_price: :asc)
  }

  scope :ordered_by_total_price_desc, -> {
    order(line_items_price: :desc)
  }

  scope :undelivered_gifts_for, -> (email) {
    where(gift: true,
          gift_recipient_notification_sent_at: nil,
          gift_recipient_email: email.to_s.downcase.strip,
          aasm_state: %w[paid dispatched delivered])
  }

  scope :by_state, -> (state) { where(aasm_state: state) }

  scope :by_number_query, -> (q) {
    where("number ILIKE ?", "%#{q}%")
  }

  scope :by_address_identification_number_query, -> (q) {
    subselect = Folio::Address::Base.where("identification_number LIKE ?", "%#{q}%").select(:id)
    where(primary_address_id: subselect).or(where(secondary_address_id: subselect))
  }

  scope :by_confirmed_at_range, -> (range_str) {
    from, to = range_str.split(/ ?- ?/)

    runner = self

    if from.present?
      from_date_time = Time.zone.parse(from)
      runner = runner.where("confirmed_at >= ?", from_date_time)
    end

    if to.present?
      to = "#{to} 23:59" if to.exclude?(":")
      to_date_time = Time.zone.parse(to)
      runner = runner.where("confirmed_at <= ?", to_date_time)
    end

    runner
  }

  scope :by_paid_at_range, -> (range_str) {
    from, to = range_str.split(/ ?- ?/)

    runner = self

    if from.present?
      from_date_time = Time.zone.parse(from)
      runner = runner.where("paid_at >= ?", from_date_time)
    end

    if to.present?
      to = "#{to} 23:59" if to.exclude?(":")
      to_date_time = Time.zone.parse(to)
      runner = runner.where("paid_at <= ?", to_date_time)
    end

    runner
  }

  scope :by_subscription_state, -> (subscription_state) {
    if subscription_state == "active"
      where(boutique_subscription_id: Boutique::Subscription.active.select(:id))
    elsif subscription_state == "inactive"
      where(boutique_subscription_id: Boutique::Subscription.inactive.select(:id))
    elsif subscription_state == "none"
      where(boutique_subscription_id: nil)
    end
  }

  scope :by_subsequent_subscription, -> (str) {
    with_subscription = where.not(boutique_subscription_id: nil)

    if str == "subsequent"
      with_subscription.where.not(original_payment_id: nil)
    elsif str == "new"
      with_subscription.where(original_payment_id: nil)
    else
      none
    end
  }

  # Filters by the pricing the order was confirmed with, based on the line item
  # snapshots written by Boutique::LineItem#imprint. A pending order has no
  # snapshots yet, so it always counts as "regular".
  scope :by_intro_pricing, -> (str) {
    intro_line_items = Boutique::LineItem.where.not(intro_duration_months: nil)

    case str
    when "free"
      where(id: intro_line_items.where(unit_price: 0).select(:boutique_order_id))
    when "discounted"
      where(id: intro_line_items.where("unit_price > 0").select(:boutique_order_id))
    when "regular"
      where.not(id: intro_line_items.select(:boutique_order_id))
    else
      all
    end
  }

  scope :by_product_id, -> (product_id) {
    ids_subselect = Boutique::LineItem.where(product_id:)
                                      .select(:boutique_order_id)
    where(id: ids_subselect)
  }

  scope :by_number_range_from, -> (number) {
    where("number::INTEGER >= ?", number)
  }

  scope :by_number_range_to, -> (number) {
    where("number::INTEGER <= ?", number)
  }

  scope :by_total_price_range_from, -> (total_price) {
    where.not(total_price: nil).where("total_price >= ?", total_price)
  }

  scope :by_total_price_range_to, -> (total_price) {
    where.not(total_price: nil).where("total_price <= ?", total_price)
  }

  scope :by_gift, -> (bool) {
    case bool
    when true, "true"
      where(gift: true)
    when false, "false"
      where(gift: false)
    else
      all
    end
  }

  scope :by_voucher_title, -> (voucher_title) {
    where(boutique_voucher_id: Boutique::Voucher.by_query(voucher_title).select(:id))
  }

  scope :by_primary_address_country_code, -> (country_code) {
    if country_code == "other"
      subselect = Folio::Address::Primary.where.not(country_code: ["CZ", "SK"]).select(:id)
      where(primary_address_id: nil).or(where(primary_address_id: subselect))
    else
      subselect = Folio::Address::Primary.where(country_code:).select(:id)
      where(primary_address_id: subselect)
    end
  }

  scope :by_non_pending_order_count_range_from, -> (order_count) {
    if order_count && (order_count.is_a?(Numeric) || (order_count.is_a?(String) && order_count.match?(/\d+/)))
      subselect = Boutique::Order.except_pending
                                 .group(:folio_user_id)
                                 .select(:folio_user_id)
                                 .having("COUNT(*) >= ?", order_count)
      where(folio_user_id: subselect)
    else
      none
    end
  }

  scope :by_non_pending_order_count_range_to, -> (order_count) {
    if order_count && (order_count.is_a?(Numeric) || (order_count.is_a?(String) && order_count.match?(/\d+/)))
      subselect = Boutique::Order.except_pending
                                 .group(:folio_user_id)
                                 .select(:folio_user_id)
                                 .having("COUNT(*) <= ?", order_count)
      where(folio_user_id: subselect)
    else
      none
    end
  }

  scope :sort_by_number_asc, -> { order(number: :asc) }
  scope :sort_by_number_desc, -> { order(number: :desc) }
  scope :sort_by_price_asc, -> { order(total_price: :asc) }
  scope :sort_by_price_desc, -> { order(total_price: :desc) }
  scope :sort_by_confirmed_at_asc, -> { order(confirmed_at: :asc) }
  scope :sort_by_confirmed_at_desc, -> { order(confirmed_at: :desc) }
  scope :sort_by_paid_at_asc, -> { order("#{table_name}.paid_at ASC NULLS LAST") }
  scope :sort_by_paid_at_desc, -> { order("#{table_name}.paid_at DESC NULLS LAST") }

  pg_search_scope :by_query,
                  against: {
                    number: "A",
                    email: "B",
                    first_name: "B",
                    last_name: "B",
                    invoice_number: "B",
                  },
                  ignoring: :accents,
                  using: { tsearch: { prefix: true } }

  validates :email,
            :first_name,
            :last_name,
            :base_number,
            :number,
            :line_items,
            presence: true,
            unless: :pending?

  validates :site,
            presence: true,
            if: -> { Boutique.config.products_belong_to_site && !pending? }

  validates :email,
            format: { with: Devise.email_regexp },
            unless: :pending?,
            allow_nil: true

  validate :validate_voucher_code, unless: :subsequent?
  validate :validate_email_not_already_registered, unless: -> { Boutique.config.allow_guest_checkout_with_registered_email }
  validate :validate_line_items_subscription_recurring

  validates :gift_recipient_email,
            :gift_recipient_notification_scheduled_for,
            presence: true,
            if: -> { gift? && !pending? }

  validates :gift_recipient_first_name,
            :gift_recipient_last_name,
            presence: true,
            if: -> { gift? && requires_address? && !pending? }

  validate :validate_gift_recipient_notification_scheduled_for_is_in_future

  validates :gift_recipient_email,
            format: { with: Devise.email_regexp },
            if: -> { gift? && !pending? },
            allow_nil: true

  validates :pickup_point_id,
            presence: true,
            if: -> { requires_pickup_point_id? && !pending? }

  validates :age_verification,
            acceptance: true,
            if: :requires_age_verification?

  before_validation :unset_unwanted_gift_attributes
  before_validation :downcase_emails

  attr_accessor :force_address_validation
  attr_accessor :force_gift_recipient_notification_scheduled_for_validation
  attr_reader :removed_voucher_code

  attribute :age_verification, :boolean

  has_sanitized_fields :first_name,
                       :last_name,
                       :email,
                       :gift_recipient_first_name,
                       :gift_recipient_last_name,
                       :gift_recipient_email

  aasm do
    state :pending, initial: true
    state :confirmed, color: "red"
    state :waiting_for_offline_payment, color: "red"
    state :paid, color: "yellow"
    state :dispatched, color: "green"
    state :delivered, color: "green"
    state :cancelled, color: "dark"

    states = Boutique::Order.aasm.states.map(&:name)

    event :confirm, private: true do
      transitions from: :pending, to: :confirmed

      before do
        self.confirmed_at ||= current_time_from_proper_timezone

        # FIXME: don't validate 2 times, set_numbers + imprint + set_site should be run after validations are done
        validate_voucher_code unless subsequent?

        set_numbers
        imprint
        set_site

        self.email ||= user.try(:email)

        before_confirm
      end

      after do
        if subsequent?
          charge_recurrent_payment!
        else
          use_voucher!
        end


        after_confirm
      end
    end

    event :wait_for_offline_payment, private: true do
      transitions from: :confirmed, to: :waiting_for_offline_payment

      after do
        invite_user!
      end
    end

    event :pay, private: true do
      transitions from: %i[confirmed waiting_for_offline_payment], to: :paid

      before do
        self.paid_at ||= current_time_from_proper_timezone

        set_invoice_number

        before_pay

        # if digital_only?
        #   self.dispatched_at = paid_at
        #   self.delivered_at = paid_at
        #   self.aasm_state = "delivered"
        # end
      end

      after do
        if subsequent?
          subscription.prolong!
        else
          invite_user!
          set_up_subscription! unless subsequent?
        end

        after_pay
      end

      after_commit do
        if subsequent?
          if subscription && subscription.period == 12
            mailer_paid_subsequent.deliver_later
          end
        else
          mailer_paid.deliver_later
        end

        if digital_only?
          # FIXME
          dispatch!
          deliver!
        end
      end
    end

    event :dispatch do
      transitions from: :paid, to: :dispatched

      before do
        self.dispatched_at ||= current_time_from_proper_timezone

        before_dispatch
      end

      after do
        after_dispatch
      end
    end

    event :deliver do
      transitions from: :dispatched, to: :delivered

      before do
        self.delivered_at ||= current_time_from_proper_timezone

        before_deliver
      end

      after do
        after_deliver
      end
    end

    event :cancel do
      transitions from: states.without(:cancelled), to: :cancelled

      before do
        self.cancelled_at ||= current_time_from_proper_timezone

        before_cancel
      end

      after do
        tear_down_subscription!

        after_cancel
      end
    end

    event :revert_cancelation, private: true do
      transitions from: :cancelled, to: :delivered, guard: :delivered_at?
      transitions from: :cancelled, to: :dispatched, guard: :dispatched_at?
      transitions from: :cancelled, to: :paid, guard: :paid_at?
      transitions from: :cancelled, to: :confirmed, guard: :confirmed_at?
      transitions from: :cancelled, to: :pending

      before do
        # tear_down_subscription! stamped this onto the subscription, keep it
        # around for restore_subscription! to recognize its own mark
        @cancelled_at_before_revert = cancelled_at

        self.cancelled_at = nil

        before_revert_cancelation
      end

      after do
        restore_subscription!

        after_revert_cancelation
      end
    end
  end

  EVENT_CALLBACKS.each do |cb|
    define_method cb do
      # override in main app if needed
    end
  end

  MAILER_ACTIONS.each do |a|
    define_method "mailer_#{a}" do
      # override in main app if needed
      Boutique::OrderMailer.send(a, self)
    end
  end

  def self.secret_hash_length
    16
  end

  def full_name
    if first_name.present? || last_name.present?
      "#{first_name} #{last_name}".strip
    else
      email
    end
  end

  def gift_recipient_full_name
    return unless gift?

    if gift_recipient_first_name.present? || gift_recipient_last_name.present?
      "#{gift_recipient_first_name} #{gift_recipient_last_name}".strip
    else
      gift_recipient_email
    end
  end

  def to_label
    [
      number,
      full_name,
    ].compact.join(" – ")
  end

  def line_items_price
    super || line_items.sum(&:price)
  end

  def line_items_price_without_discount
    line_items.sum(&:price_without_discount)
  end

  def shipping_price
    super || begin
      return 0 if digital_only? || shipping_method.nil?

      if shipping_method.requires_pickup_point? && pickup_point_country_code.present?
        shipping_method.price_for(pickup_point_country_code)
      else
        shipping_method.price_for(primary_address.try(:country_code))
      end
    end
  end

  def packages_count
    return 0 if line_items.empty?

    # TODO: implement for order with multiple line items
    product = line_items.first.product

    if product.subscription? && product.has_subscription_frequency?
      product.subscription_frequency_in_issues_per_year
    else
      1
    end
  end

  def discount
    super || begin
      return 0 unless voucher.present? &&
                      voucher.applicable?

      voucher_discount = if voucher.discount_in_percentages?
        p = line_items_price_without_discount
        p += shipping_price if voucher.discount == 100 || shipping_price_invoiced_separately?

        (p * 0.01 * voucher.discount).round
      else
        voucher.discount
      end

      # The voucher percentage is taken off the regular price, so whatever the
      # line item is already reduced by has to be subtracted again - otherwise a
      # voucher on an introductory price would discount the same money twice and
      # could push the order down to zero, past the payment gateway and thus
      # past the recurrence the subscription needs.
      product_discount = line_items.sum(&:unit_discount)

      [voucher_discount - product_discount, 0].max
    end
  end

  def total_price
    super || [line_items_price + shipping_price - discount.to_i, 0].max
  end

  def total_price_vat
    return 0 if total_price == 0

    line_items.sum(&:price_vat) + shipping_price_vat
  end

  def total_price_without_vat
    (total_price - total_price_vat.to_d).to_f
  end

  def free?
    total_price.zero?
  end

  # A free introductory subscription still has to go through the payment gateway.
  # The card gets authorized for 0 without being charged, so that the first real
  # payment at the end of the introductory period has a recurrence to build on.
  def zero_amount_authorization?
    free? && line_items.any? { |li| li.subscription? && li.free_intro? }
  end

  # Whether the line item may still be bought for the introductory price of its
  # product, see Boutique.config.intro_eligibility_proc. The offer belongs to
  # whoever ends up holding the subscription, see #intro_beneficiary.
  #
  # The beneficiary is passed twice on purpose - as an account when one matches,
  # and as a bare e-mail always. A gift bought for somebody who has never signed
  # up has no account to look anything up by, and neither does a gift that is
  # waiting to be handed over, see .undelivered_gifts_for.
  #
  # Memoized per beneficiary and product - #unit_price asks on every render and
  # the e-mails change while the customer is still in the checkout.
  def intro_eligible_for?(line_item)
    key = [gift?, folio_user_id, intro_beneficiary_email, line_item.product_id]

    @intro_eligible ||= {}
    return @intro_eligible[key] if @intro_eligible.key?(key)

    @intro_eligible[key] = Boutique.config
                                   .intro_eligibility_proc
                                   .call(line_item:,
                                         user: intro_beneficiary,
                                         email: intro_beneficiary_email)
  end

  # The line item the customer picked an introductory offer for without being
  # entitled to it - the checkout prices it regularly and has to say why.
  def denied_intro_line_item
    line_items.detect(&:intro_denied?)
  end

  def is_paid?
    paid_at?
  end

  def is_unpaid?
    !is_paid?
  end

  def shipping_vat_rate_value
    21
  end

  def shipping_price_vat
    (shipping_price * (shipping_vat_rate_value.to_d / (100 + shipping_vat_rate_value))).round(2).to_f
  end

  def shipping_price_without_vat
    (shipping_price - shipping_price_vat.to_d).to_f
  end

  def shipping_info
    # TODO: move to Shipping model
    line_items.first.product.shipping_info
  end

  def shipping_price_invoiced_separately?
    shipping_label.present?
  end

  def allowed_shipping_methods
    line_items.first.product.shipping_methods
  end

  def countries_whitelist
    nil
  end

  def requires_pickup_point_id?
    shipping_method.present? && shipping_method.requires_pickup_point?
  end

  def requires_age_verification?
    line_items.any? { |li| li.product.age_restricted? }
  end

  def add_line_item!(product, amount: 1, renewed_subscription: nil, additional_options: {})
    Boutique::Order.transaction do
      if ::Boutique.config.use_cart_in_orders
        if line_item = line_items.all.find { |li| li.product_id == product.id }
          line_item.amount += amount
          line_item.subscription_recurring = nil
          line_item.save!
        else
          line_items.build(product:,
                           amount:)
        end
      else
        # TODO: add line item count validation
        if line_item = line_items.first
          line_item.update!(product:,
                            product_variant: nil,
                            amount:,
                            subscription_recurring: nil,
                            subscription_starts_at: nil)

          remove_voucher_not_relevant_for(product)
        else
          line_items.build(product:,
                           amount:)
        end

        if renewed_subscription.present? && renewed_subscription.product_variant.product == product
          self.renewed_subscription = renewed_subscription
        else
          self.renewed_subscription = nil
        end
      end

      self.site = product.site

      after_add_line_item(additional_options)

      remove_inapplicable_voucher

      save!
    end
  end

  def after_add_line_item(additional_options = {})
    nil
  end

  def assign_voucher_by_code(code)
    self.voucher_code = code
    validate_voucher_code(ignore_blank: false)
    save(validate: false) if errors.empty?
  end

  def recurrent_payment_available?
    (!free? || zero_amount_authorization?) && line_items.any?(&:subscription?)
  end

  def recurrent_payment_enabled_by_default?
    (!free? || zero_amount_authorization?) &&
      line_items.any? { |li| li.subscription? && li.subscription_recurrent_by_default? }
  end

  def digital_only?
    line_items.all?(&:digital_only?)
  end

  def subsequent?
    original_payment_id?
  end

  def giftable?
    renewed_subscription.nil?
  end

  def checkout_title
    line_items.first.try(:product).try(:title).presence || self.class.model_name.human
  end

  def subscription_period_to_human
    subscription_period = line_items.first.try(:subscription_period)

    return unless subscription_period.present?

    case subscription_period
    when 12
      I18n.t("datetime.each.year")
    else
      I18n.t("datetime.each.month", count: subscription_period)
    end
  end

  def package_tracking_url
    return if package_tracking_number.nil?
    return if shipping_method.nil?

    shipping_method.tracking_url(package_tracking_number)
  end

  def invoice_note
    nil
  end

  def charge_recurrent_payment!
    return unless confirmed? && subsequent?

    begin
      payment = Boutique::GoPay::Api.new.create_recurrent_payment(self)
      payments.create!(remote_id: payment["id"],
                       payment_method: payment["payment_instrument"])
    rescue GoPay::Error => error
      if error.body["errors"].any? { |e| e["error_code"] == 342 }
        # 342: PAYMENT_RECURRENCE_STOPPED
        # cancel subscription if recurrence was stopped in GoPay admin
        subscription.cancel!
      else
        raise error
      end
    end
  end

  def deliver_gift!
    return if !gift? || gift_recipient_notification_sent_at?

    transaction do
      self.gift_recipient = Folio::User.find_by(email: gift_recipient_email)

      if gift_recipient.present?
        Boutique::OrderMailer.gift_notification(self).deliver_later
      else
        self.gift_recipient = Folio::User.invite!(email: gift_recipient_email,
                                                  first_name: gift_recipient_first_name,
                                                  last_name: gift_recipient_last_name,
                                                  primary_address: primary_address.try(:dup),
                                                  source_site: site) do |u|
          u.skip_invitation = true
        end

        Boutique::OrderMailer.gift_notification_with_invitation(self, gift_recipient.raw_invitation_token).deliver_later
      end

      if subscription.present?
        subscription.update_columns(folio_user_id: gift_recipient_id,
                                    updated_at: current_time_from_proper_timezone)
      end
    end

    now = current_time_from_proper_timezone
    update_columns(gift_recipient_id:,
                   gift_recipient_notification_sent_at: now,
                   updated_at: now)
  end

  def requires_address?
    !digital_only?
  end

  def self.invoice_host_site
    nil
  end

  def self.console_additional_index_action(record, context)
    nil
  end

  def self.csv_attribute_names
    %i[number email full_name line_items total_price primary_address secondary_address confirmed_at paid_at aasm_state invoice]
  end

  def csv_attributes(controller)
    self.class.csv_attribute_names.map do |attr|
      case attr
      when :full_name
        user.try(:full_name) || primary_address.try(:name)
      when :line_items
        line_items.map(&:to_console_label).join(", ")
      when :primary_address, :secondary_address
        send(attr).try(:to_label)
      when :confirmed_at, :paid_at
        t = send(attr)
        I18n.l(t, format: :console_short) if t.present?
      when :invoice
        invoice_number
      when :aasm_state
        aasm.human_state
      else
        send(attr)
      end
    end
  end

  private
    # Whoever ends up holding the subscription the introductory offer is for -
    # the recipient of a gift, see #set_up_subscription!, the customer otherwise.
    # The checkout does not require a log in, so the customer is whoever the
    # order belongs to, or the account registered under the e-mail they filled
    # in. Nil when nobody can be recognized yet, which counts as eligible.
    def intro_beneficiary
      recognized = Folio::User.find_by(email: intro_beneficiary_email) if intro_beneficiary_email

      # a gift belongs to the recipient alone - the customer paying for it keeps
      # their own entitlement, they are just not the one using it up
      return recognized if gift?

      user || recognized
    end

    # #downcase_emails only runs once the order gets validated, and the
    # beneficiary has to be recognized before that.
    #
    # A signed in customer only gets #email copied over from their account on
    # confirm!, so up until then their own address is the only one there is.
    def intro_beneficiary_email
      raw_email = gift? ? gift_recipient_email : (email.presence || user&.email)

      raw_email&.downcase&.strip.presence
    end

    def set_numbers
      return if base_number.present?

      year_prefix = confirmed_at.year.to_s.last(2)
      self.base_number = ActiveRecord::Base.nextval("boutique_orders_base_number_seq")

      # format: 2200001, 2200002 ... 2309998, 2309999
      self.number = year_prefix + base_number.to_s.rjust(5, "0")
    end

    def invoice_number_prefix
      nil
    end

    def set_invoice_number
      return if invoice_number.present?
      # nothing was charged, there is nothing to invoice
      return if zero_amount_authorization?

      if Boutique.config.invoice_number_resets_each_year && !Boutique::Order.where("paid_at >= ?", paid_at.beginning_of_year).exists?
        Boutique::Order.connection.execute("ALTER SEQUENCE boutique_orders_invoice_base_number_seq RESTART;")
      end
      invoice_number_base = ActiveRecord::Base.nextval("boutique_orders_invoice_base_number_seq")

      if Boutique.config.invoice_number_with_year_prefix
        year_prefix = paid_at.year.to_s.last(2)
      end

      self.invoice_number = [
        invoice_number_prefix,
        year_prefix,
        invoice_number_base.to_s.rjust(Boutique.config.invoice_number_base_length, "0")
      ].compact.join
    end

    def invite_user!
      return if user.present? && user.created_by_invite? && user.invitation_accepted?

      self.user ||= Folio::User.find_by(email:)

      transaction do
        # invite user if needed
        if user.nil?
          self.user = Folio::User.invite!(email:,
                                          first_name:,
                                          last_name:,
                                          use_secondary_address:,
                                          primary_address: gift? ? nil : primary_address.try(:dup),
                                          secondary_address: secondary_address.try(:dup),
                                          source_site: site)
          raise "New User (for order #{self.number}) have errors! #{user.errors.full_messages}" if user.errors.any?
        elsif user.created_by_invite? && !user.invitation_accepted?
          user.invite!
        end

        # save user relation if needed
        if folio_user_id_changed?
          update_columns(folio_user_id: user.id,
                        updated_at: current_time_from_proper_timezone)
        end
      end
    end

    def set_up_subscription!
      li = line_items.select(&:subscription?)

      return if li.empty?

      fail "multiple subscriptions in one order are not implemented" if li.size > 1

      line_item = li.first
      period = line_item.product.subscription_period

      if requires_address?
        address = primary_address.try(:dup)
        address.name = gift ? gift_recipient_full_name : full_name
      end

      active_from = line_item.subscription_starts_at || gift_recipient_notification_scheduled_for || paid_at

      active_until = if line_item.free_intro?
        # a free trial is paid for once, so the whole introductory block is
        # active right away; a discounted introductory price is charged for
        # every period, so the first period is a regular one
        active_from + line_item.intro_duration_months.months
      else
        active_from + period.months
      end

      cancelled_at = active_from unless line_item.subscription_recurring?

      if renewed_subscription.present? && renewed_subscription.active_until > active_from
        subscription_starts_at = renewed_subscription.active_until
        if line_item.product.has_subscription_frequency?
          # fixes badly imported subscriptions
          subscription_starts_at = (subscription_starts_at + 1.hour).beginning_of_day
        end

        line_item.update!(subscription_starts_at:)

        renewed_subscription.update!(payment: paid_payment,
                                     active_until: renewed_subscription.active_until + period.months,
                                     cancelled_at: line_item.subscription_recurring? ? nil : subscription_starts_at,
                                     primary_address: address)
        update!(subscription: renewed_subscription)
      else
        subscriber = user unless gift?

        line_item.update!(subscription_starts_at: active_from)

        create_subscription!(payment: paid_payment,
                             product_variant: line_item.product_variant,
                             user: subscriber,
                             payer: user,
                             period:,
                             active_from:,
                             active_until:,
                             cancelled_at:,
                             primary_address: address)
      end
    end

    # Undoes set_up_subscription! - a cancelled order must not leave the
    # subscription it paid for behind. Runs after the state has been persisted,
    # inside the transaction AASM wraps the event in.
    def tear_down_subscription!
      return if subscription.nil?

      if subscription_set_up_here?
        torn_down = subscription

        # dependent: :nullify clears boutique_subscription_id in the database,
        # keep the in-memory record in sync - AASM will not save it again
        self.subscription = nil

        torn_down.destroy!
      else
        # this order only prolonged an already existing subscription, so roll
        # the prolongation back and stop the recurrence instead of destroying it
        subscription.update!(cancelled_at: subscription.cancelled_at || cancelled_at,
                             active_until: subscription_active_until_before_prolongation)
      end
    end

    # Undoes tear_down_subscription! - reverting a storno puts the subscription
    # back. Which of the two branches ran back then is readable off the order:
    # only the destroying one leaves it without a subscription.
    def restore_subscription!
      # nothing below the paid state ever had a subscription
      return unless paid_at?

      if subscription.present?
        restore_prolonged_subscription!
      else
        set_up_subscription!

        # create_subscription! only assigns the foreign key in memory and AASM
        # has already saved the order by now
        update_column(:boutique_subscription_id, subscription.id) if subscription.present?
      end
    end

    def restore_prolonged_subscription!
      attrs = {}

      # only undo the cancellation that the storno itself caused - a customer
      # who had stopped the recurrence before it must stay stopped
      attrs[:cancelled_at] = nil if subscription.cancelled_at == @cancelled_at_before_revert

      if subscription.active_until.present?
        attrs[:active_until] = subscription.active_until + subscription.period.months
      end

      subscription.update!(attrs) if attrs.any?
    end

    # True when this very order brought the subscription into existence. Orders
    # that renew (renewed_subscription) or recur (subsequent?) only extend one
    # that was already there, and so does any later order attached to it - such
    # an order paid for a period of its own, so the subscription has to survive.
    def subscription_set_up_here?
      return false if subsequent?
      return false if renewed_subscription_id?

      !subscription.orders.where.not(id:).exists?
    end

    # Gives back the single period this order paid for.
    def subscription_active_until_before_prolongation
      active_until = subscription.active_until
      return if active_until.nil?

      rolled_back = active_until - subscription.period.months

      # set_up_subscription! snapshots the start of the period this order paid
      # for on the line item, which is more precise than the arithmetic above -
      # adding and subtracting months is not a round trip around shorter months.
      # Only usable when this order paid for the last period though, an older
      # one must not give up what the orders after it paid for.
      starts_at = line_items.detect(&:subscription?).try(:subscription_starts_at)
      return rolled_back if starts_at.nil? || starts_at < rolled_back

      # cancelling an order can only ever shorten a subscription
      [starts_at, active_until].min
    end

    def set_site
      self.site ||= line_items.first.product.site if line_items.present?
    end

    def use_voucher!
      # TODO: make this work with multiple line items
      voucher.use! if voucher.try(:applicable_for?, line_items.first.product)
    end

    def imprint
      line_items.each { |li| li.imprint }

      self.line_items_price = line_items_price
      self.discount = discount
      self.shipping_price = shipping_price
      self.shipping_label = shipping_method.to_label if shipping_method.present?
      self.total_price = total_price
    end

    def downcase_emails
      self.email = email.downcase.strip if email && email_changed?
      self.gift_recipient_email = gift_recipient_email.downcase.strip if gift_recipient_email && gift_recipient_email_changed?
    end

    def remove_voucher_not_relevant_for(product)
      return if voucher_code.blank?

      voucher_for_code = Boutique::Voucher.find_by_token_case_insensitive(voucher_code)
      remove_voucher if voucher_for_code && !voucher_for_code.relevant_for?(product)
    end

    def remove_inapplicable_voucher
      return if voucher_code.blank?

      remove_voucher unless Boutique::Voucher.find_by_token_case_insensitive(voucher_code)&.applicable?
    end

    def remove_voucher
      @removed_voucher_code = voucher_code
      self.voucher = nil
      self.voucher_code = nil
    end

    def validate_voucher_code(ignore_blank: true)
      return unless pending? || aasm.from_state == :pending

      if voucher_code.blank?
        errors.add(:voucher_code, :blank) unless ignore_blank
      else
        found_voucher = Boutique::Voucher.find_by_token_case_insensitive(voucher_code)

        if found_voucher.nil? || found_voucher.used_up?
          errors.add(:voucher_code, :invalid)
        elsif !found_voucher.published?
          errors.add(:voucher_code, :expired)
        elsif !found_voucher.relevant_for?(line_items.first.product)
          errors.add(:voucher_code, :not_applicable_for)
        end

        if errors[:voucher_code].empty?
          self.voucher = found_voucher
        else
          self.voucher = nil
        end
      end
    end

    def should_validate_address?
      force_address_validation || requires_address? && !pending?
    end

    def unset_unwanted_gift_attributes
      return if pending? || gift?

      self.gift_recipient_email = nil
      self.gift_recipient_first_name = nil
      self.gift_recipient_last_name = nil
      self.gift_recipient_notification_scheduled_for = nil
    end

    def validate_email_not_already_registered
      return if email.nil?
      return if user.present?
      return unless aasm.from_state == :pending

      if Folio::User.where(email:).exists?
        errors.add(:email, :already_registered)
      end
    end

    def validate_gift_recipient_notification_scheduled_for_is_in_future
      if force_gift_recipient_notification_scheduled_for_validation &&
         gift_recipient_notification_scheduled_for &&
         gift_recipient_notification_scheduled_for <= Time.current &&
        errors.add(:gift_recipient_notification_scheduled_for, :in_the_past)
      end
    end

    def validate_line_items_subscription_recurring
      # validate only during checkout
      return unless aasm.from_state == :pending
      return unless recurrent_payment_available?

      valid_options = if recurrent_payment_enabled_by_default?
        [true]
      else
        [true, false]
      end

      if line_items.any? { |line_item| !line_item.marked_for_destruction? && line_item.requires_subscription_recurring? && valid_options.exclude?(line_item.subscription_recurring) }
        errors.add(:line_items, :missing_subscription_recurring)
      end
    end
end

# == Schema Information
#
# Table name: boutique_orders
#
#  id                                        :bigint(8)        not null, primary key
#  folio_user_id                             :bigint(8)
#  web_session_id                            :string
#  base_number                               :integer
#  number                                    :string
#  secret_hash                               :string
#  email                                     :string
#  first_name                                :string
#  last_name                                 :string
#  aasm_state                                :string           default("pending")
#  line_items_count                          :integer          default(0)
#  line_items_price                          :integer
#  total_price                               :integer
#  primary_address_id                        :bigint(8)
#  secondary_address_id                      :bigint(8)
#  use_secondary_address                     :boolean          default(FALSE)
#  confirmed_at                              :datetime
#  paid_at                                   :datetime
#  dispatched_at                             :datetime
#  cancelled_at                              :datetime
#  created_at                                :datetime         not null
#  updated_at                                :datetime         not null
#  boutique_subscription_id                  :bigint(8)
#  original_payment_id                       :bigint(8)
#  discount                                  :integer
#  voucher_code                              :string
#  boutique_voucher_id                       :bigint(8)
#  invoice_number                            :string
#  gift                                      :boolean          default(FALSE)
#  gift_recipient_email                      :string
#  gift_recipient_notification_scheduled_for :datetime
#  gift_recipient_notification_sent_at       :datetime
#  gtm_data_sent_at                          :datetime
#  site_id                                   :bigint(8)
#  gift_recipient_first_name                 :string
#  gift_recipient_last_name                  :string
#  gift_recipient_id                         :bigint(8)
#  shipping_price                            :integer
#  renewed_subscription_id                   :bigint(8)
#  referrer_url                              :string
#  shipping_method_id                        :bigint(8)
#  pickup_point_id                           :string
#  pickup_point_title                        :string
#  package_tracking_number                   :string
#  pickup_point_country_code                 :string(2)
#  delivered_at                              :datetime
#  shipping_label                            :string
#
# Indexes
#
#  index_boutique_orders_on_boutique_subscription_id  (boutique_subscription_id)
#  index_boutique_orders_on_boutique_voucher_id       (boutique_voucher_id)
#  index_boutique_orders_on_by_query                  ((((((setweight(to_tsvector('simple'::regconfig, folio_unaccent(COALESCE((number)::text, ''::text))), 'A'::"char") || setweight(to_tsvector('simple'::regconfig, folio_unaccent(COALESCE((email)::text, ''::text))), 'B'::"char")) || setweight(to_tsvector('simple'::regconfig, folio_unaccent(COALESCE((first_name)::text, ''::text))), 'B'::"char")) || setweight(to_tsvector('simple'::regconfig, folio_unaccent(COALESCE((last_name)::text, ''::text))), 'B'::"char")) || setweight(to_tsvector('simple'::regconfig, folio_unaccent(COALESCE((invoice_number)::text, ''::text))), 'B'::"char")))) USING gin
#  index_boutique_orders_on_folio_user_id             (folio_user_id)
#  index_boutique_orders_on_gift_recipient_id         (gift_recipient_id)
#  index_boutique_orders_on_number                    (number)
#  index_boutique_orders_on_original_payment_id       (original_payment_id)
#  index_boutique_orders_on_renewed_subscription_id   (renewed_subscription_id)
#  index_boutique_orders_on_shipping_method_id        (shipping_method_id)
#  index_boutique_orders_on_site_id                   (site_id)
#  index_boutique_orders_on_web_session_id            (web_session_id)
#
# Foreign Keys
#
#  fk_rails_...  (boutique_subscription_id => boutique_subscriptions.id)
#  fk_rails_...  (boutique_voucher_id => boutique_vouchers.id)
#  fk_rails_...  (folio_user_id => folio_users.id)
#  fk_rails_...  (shipping_method_id => boutique_shipping_methods.id)
#
