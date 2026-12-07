# frozen_string_literal: true

require 'yaml'

module BGP
  module Config
    def self.load(path)
      symbolize(YAML.safe_load_file(path)).tap { |c| validate!(c) }
    end

    def self.symbolize(obj)
      case obj
      when Hash then obj.to_h { |k, v| [k.to_sym, symbolize(v)] }
      when Array then obj.map { |v| symbolize(v) }
      else obj
      end
    end

    def self.validate!(c)
      %i[local_as router_id].each { |k| raise ArgumentError, "config: #{k} is required" unless c[k] }
      Array(c[:neighbors]).each do |n|
        raise ArgumentError, 'config: neighbor needs address and remote_as' unless n[:address] && n[:remote_as]
      end
      Array(c[:networks]).each { |n| Prefix.parse(n) }
      hold = c[:hold_time]
      raise ArgumentError, 'config: hold_time must be 0 or >= 3' if hold && hold != 0 && hold < 3
    end
  end
end
