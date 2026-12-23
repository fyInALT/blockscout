# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.Migrations.AddETH2030 do
  use Ecto.Migration

  def up do
    alter(table(:transactions), do: add(:eth2030, :map))

    alter table(:blocks) do
      add(:eth2030, :map)
      add(:eth2030_proof, :map)
      # Binary downloads are intentionally excluded from normal Ecto selects.
      add(:eth2030_proof_bytes, :binary)
      add(:eth2030_retry_at, :utc_datetime_usec)
    end

    execute("""
    CREATE INDEX eth2030_pending_proofs ON blocks (eth2030_retry_at NULLS FIRST, number DESC)
    WHERE consensus AND eth2030 IS NOT NULL AND eth2030->>'uniqueClaims' <> '0'
      AND eth2030_proof_bytes IS NULL
    """)

    # A transaction can be mined again on a different branch. Archive just the
    # displaced inclusion, without duplicating every canonical frame payload.
    create table(:eth2030_displaced, primary_key: false) do
      add(:block_hash, :binary, primary_key: true)
      add(:transaction_hash, :binary, primary_key: true)
      add(:inclusion, :map, null: false)
    end

    execute("""
    CREATE FUNCTION eth2030_archive_inclusion() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO eth2030_displaced VALUES (OLD.block_hash, OLD.hash, OLD.eth2030)
        ON CONFLICT DO NOTHING;
      IF NEW.block_hash IS NULL THEN NEW.eth2030 := NULL; END IF;
      RETURN NEW;
    END $$;
    """)

    execute("""
    CREATE TRIGGER eth2030_displace BEFORE UPDATE OF block_hash ON transactions
    FOR EACH ROW WHEN (OLD.eth2030 IS NOT NULL AND OLD.block_hash IS NOT NULL
      AND NEW.block_hash IS DISTINCT FROM OLD.block_hash)
    EXECUTE FUNCTION eth2030_archive_inclusion()
    """)
  end

  def down do
    execute("DROP TRIGGER eth2030_displace ON transactions")
    execute("DROP FUNCTION eth2030_archive_inclusion()")
    drop(table(:eth2030_displaced))
    drop(index(:blocks, [], name: :eth2030_pending_proofs))

    alter table(:blocks) do
      remove(:eth2030_retry_at)
      remove(:eth2030_proof_bytes)
      remove(:eth2030_proof)
      remove(:eth2030)
    end

    alter(table(:transactions), do: remove(:eth2030))
  end
end
