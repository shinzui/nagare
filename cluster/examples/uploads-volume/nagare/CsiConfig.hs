{-# LANGUAGE OverloadedStrings #-}

-- | uploads-volume on a disk of its own (EP-299): the same image as @Config.hs@, under
-- another service name, with a second ordinary volume beside the snapshot-capable one.
--
-- @attachGcePdVolume@ asks for a Compute Engine persistent disk that
-- @nagarectl storage snapshot --backend csi@ can snapshot. It needs a cloud context with
-- CSI snapshots enabled, and the whole @10Gi@ is billed while the claim exists.
module Main (main) where

import Data.Bifunctor (first)
import Nagare.Dsl.Config (emitDeployment)
import Nagare.Dsl.Presets (attachGcePdVolume, attachVolume, webService)
import Nagare.Dsl.Types (Deployment)

deployment :: Either String Deployment
deployment =
  first show $
    webService "uploads-csi" "uploads-volume"
      >>= attachGcePdVolume "uploads" "10Gi" "/uploads"
      >>= attachVolume "scratch" "1Gi" "/scratch"

main :: IO ()
main = case deployment of
  Left err -> ioError (userError err)
  Right dep -> emitDeployment dep
